/// A function body lowered once to a tree of specialized nodes.
///
/// A name that no closure can reach lives in a register of the call's frame. Every other
/// name stays in a `JSScope`, where closures and the syntax-tree evaluator find it by name,
/// so compiled and evaluated functions can call and enclose each other freely.
final class JSCompiledFunction: JSCode {
    let isArrow: Bool
    /// The register that receives `this`, or -1.
    let thisRegister: Int
    let environment: JSCompiledEnvironment
    /// The call needs no receiver and no environment record of its own.
    let entersPlainly: Bool
    /// Runs the parameter list and instantiates declarations.
    let prologue: JSNodeList<JSCompiledStatement>
    let body: JSCompiledStatement
    /// The value of a body that is one `return` statement.
    let result: JSCompiledExpression?
    /// The nodes point into these.
    private let caches: JSPropertyCaches

    init(
        name: String?,
        strict: Bool,
        referrer: JSDynamicImportReferrer?,
        resultRegister: Int,
        isArrow: Bool,
        needsReceiver: Bool,
        parameterCount: Int,
        registerCount: Int,
        needsArguments: Bool,
        thisRegister: Int,
        environment: JSCompiledEnvironment,
        entrySteps: Int,
        prologue: [JSCompiledStatement],
        body: JSCompiledStatement,
        result: JSCompiledExpression?,
        caches: JSPropertyCaches
    ) {
        self.isArrow = isArrow
        self.thisRegister = thisRegister
        self.environment = environment
        if case .none = environment {
            entersPlainly = !needsReceiver && thisRegister < 0
        } else {
            entersPlainly = false
        }
        self.prologue = JSNodeList(prologue)
        self.body = body
        self.result = result
        self.caches = caches
        super.init(
            isBytecode: false,
            name: name,
            strict: strict,
            referrer: referrer,
            parameterCount: parameterCount,
            registerCount: registerCount,
            leadingRegisterCount: 0,
            resultRegister: resultRegister,
            needsArguments: needsArguments,
            needsReceiver: needsReceiver,
            entrySteps: entrySteps
        )
    }
}

/// The environment record a compiled function enters before its body.
enum JSCompiledEnvironment {
    /// No name or `this` value has to outlive the frame.
    case none
    /// Only the names that closures can reach.
    case captured(JSEnvironmentLayout)
    /// `arguments`, or parameter expressions that create closures, use the full record.
    case full
}

/// The bindings that a compiled environment record starts with.
///
/// Every record of one layout starts with the same names in the same slots, which it shares with the
/// layout. A reference that has found the slot in one record reads it in every other without comparing
/// the name again.
final class JSEnvironmentLayout {
    /// The bindings before any code of the scope has run.
    private(set) var bindings = JSBindings()
    /// The layout has a name of its own, even if a record gets it only later.
    let isEmpty: Bool

    /// `variables` and `functions` start as `undefined`, `lexicals` without a value.
    ///
    /// Functions that the scope declares after other code of it can have run get no binding here, so
    /// that a use before the declaration finds an outer binding.
    init(
        variables: [JSIdentifier] = [],
        lexicals: [JSLexicalName] = [],
        functions: [String] = [],
        declaresFunctionsLater: Bool = false
    ) {
        for identifier in variables where !bindings.contains(identifier) {
            bindings[identifier] = JSScope.Binding(value: .undefined)
        }
        for lexical in lexicals where bindings[lexical.name] == nil {
            bindings[lexical.name] = JSScope.Binding(
                value: .undefined,
                initialized: false,
                mutable: !lexical.isConstant,
                lexical: true
            )
        }
        var addsNames = false
        for name in functions where bindings[name] == nil {
            if declaresFunctionsLater {
                addsNames = true
            } else {
                bindings[name] = JSScope.Binding(value: .undefined)
            }
        }
        isEmpty = bindings.isEmpty && !addsNames
        // A record that gains a name can hide one that a nested record has found further out.
        if !addsNames { bindings.fix() }
    }
}

/// How a statement completed. A frame holds the value of a return and the target of a label.
enum JSFlow {
    case normal
    case returned
    case broke
    case continued
    case brokeToLabel
    case continuedToLabel
}

class JSCompiledExpression {
    func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        preconditionFailure("abstract expression")
    }

    func test(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Bool {
        JSInterpreter.toBoolean(try value(interpreter, frame))
    }

    /// The value when it is a number, which avoids copying a whole `JSValue`.
    /// For another type, returns nil and leaves the value for `takeOperand()`.
    func number(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Double? {
        interpreter.operand(try value(interpreter, frame))
    }

    /// Evaluates for effects only.
    func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        _ = try value(interpreter, frame)
    }

    /// Where the value is kept, when evaluation only reads a variable. The value stays there
    /// until other code runs, so a caller can use it without a reference of its own. Nil when
    /// the read can throw or run other code, which is left to `value`.
    func storage(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> UnsafeMutablePointer<JSValue>? {
        nil
    }

    /// The value when it is a number that a constant or a variable provides, which includes
    /// the result of incrementing one. No other code runs and no reference is released.
    /// Nil when evaluation needs more than that, and then nothing has happened.
    func plainNumber(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> Double? { nil }
}

class JSCompiledStatement {
    func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        preconditionFailure("abstract statement")
    }
}

/// An immutable child list whose elements are visited without reference counting.
final class JSNodeList<Node: AnyObject> {
    let nodes: UnsafeMutablePointer<Unmanaged<Node>>
    let count: Int

    init(_ elements: [Node]) {
        count = elements.count
        nodes = .allocate(capacity: max(count, 1))
        for (index, element) in elements.enumerated() {
            (nodes + index).initialize(to: Unmanaged.passRetained(element))
        }
    }

    deinit {
        for index in 0..<count { nodes[index].release() }
        nodes.deallocate()
    }
}

extension JSNodeList<JSCompiledExpression> {
    @inline(__always)
    func value(_ index: Int, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try nodes[index]._withUnsafeGuaranteedRef { try $0.value(interpreter, frame) }
    }

    /// The values of every expression in order.
    func values(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> [JSValue] {
        // An array literal allocates its exact size, which is much faster for short lists.
        switch count {
        case 0: return []
        case 1: return [try value(0, interpreter, frame)]
        case 2: return [try value(0, interpreter, frame), try value(1, interpreter, frame)]
        case 3:
            return [
                try value(0, interpreter, frame), try value(1, interpreter, frame),
                try value(2, interpreter, frame),
            ]
        default: break
        }
        return try Array(unsafeUninitializedCapacity: count) { buffer, initialized in
            guard let base = buffer.baseAddress else { return }
            for index in 0..<count {
                (base + index).initialize(to: try value(index, interpreter, frame))
                initialized = index + 1
            }
        }
    }
}

extension JSInterpreter {
    /// Splits a value for `JSCompiledExpression.number`.
    @inline(__always)
    func operand(_ value: JSValue) -> Double? {
        if case .number(let number) = value { return number }
        executionState.pointee.operand = value
        return nil
    }

    /// Takes the value that made `JSCompiledExpression.number` return nil.
    @inline(__always)
    func takeOperand() -> JSValue {
        let value = executionState.pointee.operand
        executionState.pointee.operand = .undefined
        return value
    }

    @inline(__always)
    func dropOperand() { executionState.pointee.operand = .undefined }

    /// Enters a compiled function whose arguments are already in its registers.
    /// `arguments` is set when the function needs the whole list.
    func enter(
        _ code: JSCode,
        node: JSFunctionNode,
        registers: UnsafeMutablePointer<JSValue>,
        closure: JSScope,
        function: JSObject?,
        this: JSValue,
        arguments: UnsafePointer<[JSValue]>?,
        newTarget: JSObject?
    ) throws -> JSValue {
        let state = executionState
        // The frame is not on the native stack, but the code that runs the function is.
        try checkStack()
        let savedDepth = state.pointee.callDepth
        guard savedDepth < limits.maximumCallDepth else {
            throw JSError.range("maximumCallDepth reached")
        }
        let frame = try state.pointee.frameStack.push()
        frame.initialize(
            to: JSFrame(
                registers: registers,
                scope: closure.reference,
                arguments: arguments,
                result: registers + code.resultRegister,
                code: Unmanaged.passUnretained(code),
                caller: state.pointee.frame,
                sourceDepth: state.pointee.sourceDepth
            )
        )
        let savedStrict = state.pointee.strict
        state.pointee.callDepth = savedDepth + 1
        state.pointee.strict = code.strict
        state.pointee.frame = frame
        defer {
            if frame.pointee.scopeDepth > 0 { leaveScopes(frame) }
            state.pointee.frame = frame.pointee.caller
            state.pointee.callDepth = savedDepth
            state.pointee.strict = savedStrict
            state.pointee.frameStack.pop(frame)
        }
        do {
            if code.isBytecode {
                if code.needsReceiver {
                    (registers + JSBytecode.thisRegister).store(try receiver(this, strict: code.strict))
                }
                if bytecode(of: frame).environment != nil {
                    enterEnvironment(frame, function: function, newTarget: newTarget)
                }
                return try execute(frame)
            }
            let code = unsafeDowncast(code, to: JSCompiledFunction.self)
            if code.entersPlainly { return try runBody(code, frame) }
            return try run(
                code,
                node: node,
                frame,
                closure: closure,
                function: function,
                this: this,
                arguments: arguments,
                newTarget: newTarget
            )
        } catch {
            snapshotUnwinding()
            throw error
        }
    }

    @inline(__always)
    private func run(
        _ code: JSCompiledFunction,
        node: JSFunctionNode,
        _ frame: JSFramePointer,
        closure: JSScope,
        function: JSObject?,
        this: JSValue,
        arguments: UnsafePointer<[JSValue]>?,
        newTarget: JSObject?
    ) throws -> JSValue {
        // Converting a primitive creates an object, so every use has to share one conversion.
        var this = this
        if code.needsReceiver { this = try receiver(this, strict: code.strict) }
        if code.thisRegister >= 0 { frame.pointee.registers[code.thisRegister] = this }
        if case .none = code.environment {
            return try runBody(code, frame)
        }
        return try runInEnvironment(
            code,
            node: node,
            frame,
            closure: closure,
            function: function,
            this: this,
            arguments: arguments,
            newTarget: newTarget
        )
    }

    @inline(__always)
    private func runBody(_ code: JSCompiledFunction, _ frame: JSFramePointer) throws -> JSValue {
        if code.prologue.count > 0 { try runPrologue(code, frame) }
        try charge(code.entrySteps)
        if let result = code.result {
            return try result.value(self, frame)
        }
        guard try code.body.run(self, frame) == .returned else { return .undefined }
        return frame.pointee.result.pointee
    }

    @inline(never)
    private func runPrologue(_ code: JSCompiledFunction, _ frame: JSFramePointer) throws {
        let prologue = code.prologue
        for index in 0..<prologue.count {
            _ = try prologue.nodes[index]._withUnsafeGuaranteedRef { try $0.run(self, frame) }
        }
    }

    @inline(never)
    private func runInEnvironment(
        _ code: JSCompiledFunction,
        node: JSFunctionNode,
        _ frame: JSFramePointer,
        closure: JSScope,
        function: JSObject?,
        this: JSValue,
        arguments: UnsafePointer<[JSValue]>?,
        newTarget: JSObject?
    ) throws -> JSValue {
        guard case .captured(let layout) = code.environment else {
            guard let function else { preconditionFailure("a full environment needs its function") }
            let environments = try prepareUser(
                node,
                closure: closure,
                function: function,
                this: this,
                arguments?.pointee ?? [],
                newTarget: newTarget
            )
            defer {
                recycleScopeIfUnregistered(environments.body)
                if environments.function !== environments.body {
                    recycleScopeIfUnregistered(environments.function)
                }
            }
            frame.pointee.scope = environments.body.reference
            return try withExtendedLifetime(environments) { try runBody(code, frame) }
        }
        let scope = makeScope(parent: closure)
        scope.isVarScope = true
        scope.varScopeRaw = Unmanaged.passUnretained(scope).toOpaque()
        let token = Unmanaged.passUnretained(code).toOpaque()
        setStaticLayout(scope, raw: token)
        if !code.isArrow {
            if node.usesFunctionObject {
                scope.function = function
                scope.newTarget = newTarget
            }
            if code.needsReceiver { scope.thisValue = this }
        }
        if !layout.isEmpty { scope.install(layout) }
        frame.pointee.scope = scope.reference
        defer { recycleScopeIfUnregistered(scope) }
        return try withExtendedLifetime(scope) { try runBody(code, frame) }
    }

    @inline(__always)
    private func receiver(_ this: JSValue, strict: Bool) throws -> JSValue {
        if strict { return this }
        switch this {
        case .object: return this
        case .undefined, .null: return .object(globalObject)
        default: return .object(try toObject(this))
        }
    }

    /// Calls a compiled function with an argument list.
    func runCompiled(
        _ code: JSCode,
        node: JSFunctionNode,
        closure: JSScope,
        function: JSObject?,
        this: JSValue,
        _ arguments: [JSValue],
        newTarget: JSObject?
    ) throws -> JSValue {
        let registers = try executionState.pointee.frameStack.reserve(for: code)
        defer { executionState.pointee.frameStack.release(registers, for: code) }
        for index in 0..<min(arguments.count, code.parameterCount) {
            (registers + index).initialize(to: arguments[index])
        }
        return try withUnsafePointer(to: arguments) { arguments in
            try enter(
                code,
                node: node,
                registers: registers,
                closure: closure,
                function: function,
                this: this,
                arguments: code.needsArguments ? arguments : nil,
                newTarget: newTarget
            )
        }
    }
}

extension JSInterpreter {
    /// The compiled form of `node`, or nil when the evaluator has to run it.
    @inline(__always)
    func compiledCode(for node: JSFunctionNode) throws -> JSCode? {
        if let code = node.compiled { return code }
        return node.canCompile ? try compile(node) : nil
    }

    @inline(never)
    private func compile(_ node: JSFunctionNode) throws -> JSCode? {
        let stackLimit = executionState.pointee.stackLimit
        do {
            node.compiled = try JSBytecodeCompiler.compile(node, stackLimit: stackLimit)
        } catch JSBytecodeCompiler.Failure.stackExhausted {
            // A call with more room on the stack can compile the function.
            throw JSError.range("native stack nesting is too deep")
        } catch {
            node.compiled = JSFunctionCompiler.compile(node, stackLimit: stackLimit)
        }
        node.canCompile = node.compiled != nil
        return node.compiled
    }
}
