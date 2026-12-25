/// A function body lowered once to a tree of specialized nodes.
///
/// A name that no closure can reach lives in a register of the call's frame. Every other
/// name stays in a `JSScope`, where closures and the syntax-tree evaluator find it by name,
/// so compiled and evaluated functions can call and enclose each other freely.
final class JSCompiledFunction {
    let name: String?
    let strict: Bool
    /// The script or module that defined the function.
    let referrer: JSDynamicImportReferrer?
    /// The register of a `return` value.
    let resultRegister: Int
    let isArrow: Bool
    /// The function or its closures read `this` or the function object.
    let needsReceiver: Bool
    let parameterCount: Int
    let registerCount: Int
    /// The parameter list needs every argument, including those without a parameter.
    let needsArguments: Bool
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
        prologue: [JSCompiledStatement],
        body: JSCompiledStatement,
        result: JSCompiledExpression?,
        caches: JSPropertyCaches
    ) {
        self.name = name
        self.strict = strict
        self.referrer = referrer
        self.resultRegister = resultRegister
        self.isArrow = isArrow
        self.needsReceiver = needsReceiver
        self.parameterCount = parameterCount
        self.registerCount = registerCount
        self.needsArguments = needsArguments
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
/// Every record of one layout declares the same names in the same order in a table of the same
/// size, which gives each name one bucket. A reference that has found the bucket in one record
/// reads it in every other without comparing the name again.
final class JSEnvironmentLayout {
    struct Name {
        let identifier: JSIdentifier
        let packed: PackedASCII
        /// The binding before any code of the scope has run.
        let initial: JSScope.Binding
    }

    let names: [Name]
    /// Functions that the scope declares after other code of it can have run. The table only
    /// reserves room for them, so that a use before the declaration finds an outer binding.
    let reserved: Int
    let capacity: Int
    /// Whether every record has its names in the same buckets.
    let isFixed: Bool

    /// `variables` and `functions` start as `undefined`, `lexicals` without a value.
    init(
        variables: [JSIdentifier] = [],
        lexicals: [JSLexicalName] = [],
        functions: [String] = [],
        declaresFunctionsLater: Bool = false
    ) {
        var seen = Set<String>()
        var names: [Name] = []
        var isFixed = true
        func add(_ identifier: JSIdentifier, _ initial: JSScope.Binding) {
            guard seen.insert(identifier.name).inserted else { return }
            if identifier.packed == nil { isFixed = false }
            names.append(
                Name(identifier: identifier, packed: identifier.packed ?? PackedASCII(), initial: initial)
            )
        }
        for identifier in variables { add(identifier, JSScope.Binding(value: .undefined)) }
        for lexical in lexicals {
            add(
                JSIdentifier(lexical.name),
                JSScope.Binding(
                    value: .undefined,
                    initialized: false,
                    mutable: !lexical.isConstant,
                    lexical: true
                )
            )
        }
        var reserved = 0
        for name in functions where !seen.contains(name) {
            if declaresFunctionsLater {
                seen.insert(name)
                reserved += 1
            } else {
                add(JSIdentifier(name), JSScope.Binding(value: .undefined))
            }
        }
        self.names = names
        self.reserved = reserved
        self.isFixed = isFixed && reserved == 0
        capacity = FastStringMap<JSString, JSScope.Binding>.capacity(forNames: names.count)
    }

    var isEmpty: Bool { names.isEmpty && reserved == 0 }
}

/// The state of one running compiled function. Every field is plain memory, so entering and
/// leaving a function counts no references for the frame itself.
struct JSFrame {
    let registers: UnsafeMutablePointer<JSValue>
    /// The header of the innermost environment record, from `JSScope.reference`. A block that
    /// creates a record holds it while this points to it.
    var scope: UnsafeMutableRawPointer
    /// The source site being evaluated, for traces.
    var site: Unmanaged<JSSourceSite>?
    /// The target of a labeled completion.
    var label: Int32 = -1
    /// Every argument, for a parameter list that needs them.
    let arguments: UnsafePointer<[JSValue]>?
    /// The register that receives the value of a `return` completion.
    let result: UnsafeMutablePointer<JSValue>
    let function: Unmanaged<JSCompiledFunction>
    /// The next compiled function on the stack.
    let caller: JSFramePointer?
    /// The number of evaluated functions below this one.
    let sourceDepth: Int

    @inline(__always) var environment: JSScope { JSScope.record(of: scope) }
}

typealias JSFramePointer = UnsafeMutablePointer<JSFrame>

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

extension UnsafeMutablePointer<JSValue> {
    /// The object that the value is, without a reference of its own. It lives for as long
    /// as the value stays in this storage.
    @inline(__always)
    var unretainedObject: Unmanaged<JSObject>? {
        if case .object(let object) = pointee { return Unmanaged.passUnretained(object) }
        return nil
    }

    /// Whether the value holds no reference, so that it can be overwritten without releasing it.
    @inline(__always)
    var holdsPlainData: Bool {
        switch pointee {
        case .number, .undefined, .null, .boolean: return true
        default: return false
        }
    }

    @inline(__always)
    func store(_ value: JSValue) {
        if holdsPlainData { initialize(to: value) } else { pointee = value }
    }
}

/// Registers for compiled frames. A frame that does not fit gets its own allocation,
/// so the size of a function or the depth of its calls has no separate limit.
struct JSRegisterStack {
    private static let capacity = 32_768
    private var base: UnsafeMutablePointer<JSValue>?
    private var top: UnsafeMutablePointer<JSValue>?
    private var end: UnsafeMutablePointer<JSValue>?

    @inline(__always)
    mutating func reserve(_ count: Int) -> UnsafeMutablePointer<JSValue> {
        if let start = top, let end, start + count <= end {
            top = start + count
            start.initialize(repeating: .undefined, count: count)
            return start
        }
        return reserveSlowly(count)
    }

    @inline(never)
    private mutating func reserveSlowly(_ count: Int) -> UnsafeMutablePointer<JSValue> {
        if base == nil {
            let storage = UnsafeMutablePointer<JSValue>.allocate(capacity: Self.capacity)
            base = storage
            top = storage
            end = storage + Self.capacity
            if count <= Self.capacity { return reserve(count) }
        }
        let separate = UnsafeMutablePointer<JSValue>.allocate(capacity: count)
        separate.initialize(repeating: .undefined, count: count)
        return separate
    }

    /// Frames end in the reverse order of their creation.
    @inline(__always)
    mutating func release(_ registers: UnsafeMutablePointer<JSValue>, count: Int) {
        for index in 0..<count where !(registers + index).holdsPlainData {
            (registers + index).deinitialize(count: 1)
        }
        if let base, let end, registers >= base, registers < end {
            top = registers
        } else {
            registers.deallocate()
        }
    }

    func deallocate() { base?.deallocate() }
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
        _ code: JSCompiledFunction,
        node: JSFunctionNode,
        registers: UnsafeMutablePointer<JSValue>,
        closure: JSScope,
        function: JSObject?,
        this: JSValue,
        arguments: UnsafePointer<[JSValue]>?,
        newTarget: JSObject?
    ) throws -> JSValue {
        let state = executionState
        var frame = JSFrame(
            registers: registers,
            scope: closure.reference,
            arguments: arguments,
            result: registers + code.resultRegister,
            function: Unmanaged.passUnretained(code),
            caller: state.pointee.frame,
            sourceDepth: state.pointee.sourceDepth
        )
        return try withUnsafeMutablePointer(to: &frame) { frame in
            // The frame is the newest value on the native stack.
            guard UInt(bitPattern: frame) > state.pointee.stackLimit.lowerBound else {
                throw JSError.range("native stack nesting is too deep")
            }
            let savedDepth = state.pointee.callDepth
            guard savedDepth < limits.maximumCallDepth else {
                throw JSError.range("maximumCallDepth reached")
            }
            let savedStrict = state.pointee.strict
            state.pointee.callDepth = savedDepth + 1
            state.pointee.strict = code.strict
            state.pointee.frame = frame
            defer {
                state.pointee.frame = frame.pointee.caller
                state.pointee.callDepth = savedDepth
                state.pointee.strict = savedStrict
            }
            do {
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
        try step()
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
            if node.usesFunctionObject || node.isMethod { scope.function = function }
            if node.usesFunctionObject { scope.newTarget = newTarget }
            if code.needsReceiver { scope.thisValue = this }
        }
        if !layout.isEmpty { scope.install(layout, token: token) }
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
        _ code: JSCompiledFunction,
        node: JSFunctionNode,
        closure: JSScope,
        function: JSObject?,
        this: JSValue,
        _ arguments: [JSValue],
        newTarget: JSObject?
    ) throws -> JSValue {
        let registers = executionState.pointee.registerStack.reserve(code.registerCount)
        defer { executionState.pointee.registerStack.release(registers, count: code.registerCount) }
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
    func compiledCode(for node: JSFunctionNode) -> JSCompiledFunction? {
        if let code = node.compiled { return code }
        return node.canCompile ? compile(node) : nil
    }

    @inline(never)
    private func compile(_ node: JSFunctionNode) -> JSCompiledFunction? {
        node.compiled = JSFunctionCompiler.compile(node, stackLimit: executionState.pointee.stackLimit)
        node.canCompile = node.compiled != nil
        return node.compiled
    }
}
