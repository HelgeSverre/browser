/// The function and receiver of a call.
class JSCompiledCallee {
    /// The source expression, for the error of a value that is not callable.
    let syntax: JSExpression

    init(_ syntax: JSExpression) { self.syntax = syntax }

    func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> (JSValue, JSValue) {
        preconditionFailure("abstract callee")
    }
}

final class JSPlainCallee: JSCompiledCallee {
    let function: JSCompiledExpression

    init(_ syntax: JSExpression, _ function: JSCompiledExpression) {
        self.function = function
        super.init(syntax)
    }

    override func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> (JSValue, JSValue)
    {
        (try function.value(interpreter, frame), .undefined)
    }
}

final class JSNamedCallee: JSCompiledCallee {
    let object: JSCompiledExpression
    let name: JSCompiledName

    init(_ syntax: JSExpression, _ object: JSCompiledExpression, _ name: JSCompiledName) {
        self.object = object
        self.name = name
        super.init(syntax)
    }

    override func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> (JSValue, JSValue)
    {
        let base = try object.value(interpreter, frame)
        return (try name.read(base, interpreter, site: self), base)
    }
}

final class JSElementCallee: JSCompiledCallee {
    let object: JSCompiledExpression
    let key: JSCompiledExpression

    init(_ syntax: JSExpression, _ object: JSCompiledExpression, _ key: JSCompiledExpression) {
        self.object = object
        self.key = key
        super.init(syntax)
    }

    override func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> (JSValue, JSValue)
    {
        let base = try object.value(interpreter, frame)
        let key = try key.value(interpreter, frame)
        return (try interpreter.readElement(base, key), base)
    }
}

final class JSPrivateCallee: JSCompiledCallee {
    let object: JSCompiledExpression
    let name: String

    init(_ syntax: JSExpression, _ object: JSCompiledExpression, _ name: String) {
        self.object = object
        self.name = name
        super.init(syntax)
    }

    override func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> (JSValue, JSValue)
    {
        let base = try object.value(interpreter, frame)
        let key = try interpreter.privateName(name, in: frame.pointee.environment)
        return (try interpreter.privateGet(base, key), base)
    }
}

/// `object?.name(...)`: the exit leaves the whole chain.
final class JSOptionalCallee: JSCompiledCallee {
    let member: JSOptionalMember

    init(_ syntax: JSExpression, _ member: JSOptionalMember) {
        self.member = member
        super.init(syntax)
    }

    override func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> (JSValue, JSValue)
    {
        let base = try member.object.value(interpreter, frame)
        if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
        return (try member.read(base, interpreter, frame), base)
    }
}

/// A parenthesized chain, which provides the receiver of its last member.
final class JSChainCallee: JSCompiledCallee {
    let chain: JSCompiledCallee

    init(_ syntax: JSExpression, _ chain: JSCompiledCallee) {
        self.chain = chain
        super.init(syntax)
    }

    override func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> (JSValue, JSValue)
    {
        do { return try chain.resolve(interpreter, frame) } catch is JSOptionalChainExit {
            return (.undefined, .undefined)
        }
    }
}

/// A callee that stays with the syntax-tree evaluator, such as `super.name`.
final class JSEvaluatedCallee: JSCompiledCallee {
    override func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> (JSValue, JSValue)
    {
        try interpreter.evaluateCallee(syntax, in: frame.pointee.environment)
    }
}

/// The operands of a call or construction.
final class JSCompiledArguments {
    let operands: JSNodeList<JSCompiledExpression>
    /// Which operands are spread, or nil when none is.
    let spreads: [Bool]?
    /// The only operand when it is a regular expression literal.
    let pattern: JSExpression?

    init(_ operands: [JSCompiledExpression], spreads: [Bool]?, pattern: JSExpression?) {
        self.operands = JSNodeList(operands)
        self.spreads = spreads
        self.pattern = pattern
    }

    @inline(__always)
    func value(_ index: Int, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try operands.value(index, interpreter, frame)
    }

    func values(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> [JSValue] {
        guard let spreads else { return try operands.values(interpreter, frame) }
        var values: [JSValue] = []
        for index in 0..<operands.count {
            let value = try value(index, interpreter, frame)
            if spreads[index] {
                values.append(contentsOf: try interpreter.iterate(value))
            } else {
                values.append(value)
            }
        }
        return values
    }
}

final class JSCall: JSCompiledExpression {
    let callee: JSCompiledCallee
    let arguments: JSCompiledArguments
    let site: JSSourceSite?

    init(_ callee: JSCompiledCallee, _ arguments: JSCompiledArguments, site: JSSourceSite?) {
        self.callee = callee
        self.arguments = arguments
        self.site = site
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let caller = frame.pointee.site
        if let site { frame.pointee.site = Unmanaged.passUnretained(site) }
        // Charge the call and its callee, as the evaluator does.
        try interpreter.step()
        let (function, receiver) = try callee.resolve(interpreter, frame)
        try interpreter.step()
        let result = try interpreter.call(
            function,
            receiver,
            arguments,
            frame,
            describedBy: callee
        )
        // An error keeps the site at which it was thrown until its trace is taken.
        frame.pointee.site = caller
        return result
    }
}

/// A call without a receiver.
final class JSFunctionCall: JSCompiledExpression {
    let callee: JSPlainCallee
    let function: JSCompiledExpression
    let arguments: JSCompiledArguments
    let site: JSSourceSite?

    init(_ callee: JSPlainCallee, _ arguments: JSCompiledArguments, site: JSSourceSite?) {
        self.callee = callee
        function = callee.function
        self.arguments = arguments
        self.site = site
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let caller = frame.pointee.site
        if let site { frame.pointee.site = Unmanaged.passUnretained(site) }
        try interpreter.step()
        if let object = function.storage(interpreter, frame)?.unretainedObject {
            // The call holds the function while its arguments and its body run.
            let function = object.takeUnretainedValue()
            try interpreter.step()
            let result = try interpreter.call(
                object: function,
                .undefined,
                arguments,
                frame,
                describedBy: callee
            )
            frame.pointee.site = caller
            return result
        }
        let function = try function.value(interpreter, frame)
        try interpreter.step()
        let result = try interpreter.call(function, .undefined, arguments, frame, describedBy: callee)
        frame.pointee.site = caller
        return result
    }

    override func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        _ = try value(interpreter, frame)
    }
}

/// `callee?.(...)`.
final class JSOptionalCall: JSCompiledExpression {
    let callee: JSCompiledCallee
    let arguments: JSCompiledArguments
    let site: JSSourceSite?

    init(_ callee: JSCompiledCallee, _ arguments: JSCompiledArguments, site: JSSourceSite?) {
        self.callee = callee
        self.arguments = arguments
        self.site = site
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let caller = frame.pointee.site
        if let site { frame.pointee.site = Unmanaged.passUnretained(site) }
        try interpreter.step()
        let (function, receiver) = try callee.resolve(interpreter, frame)
        try interpreter.step()
        if JSInterpreter.isNullish(function) {
            frame.pointee.site = caller
            throw JSOptionalChainExit()
        }
        let result = try interpreter.call(
            function,
            receiver,
            arguments,
            frame,
            describedBy: callee
        )
        frame.pointee.site = caller
        return result
    }
}

final class JSConstruction: JSCompiledExpression {
    let syntax: JSExpression
    let constructor: JSCompiledExpression
    let arguments: JSCompiledArguments

    init(_ syntax: JSExpression, _ constructor: JSCompiledExpression, _ arguments: JSCompiledArguments) {
        self.syntax = syntax
        self.constructor = constructor
        self.arguments = arguments
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try interpreter.step()
        let constructor = try constructor.value(interpreter, frame)
        let values = try arguments.values(interpreter, frame)
        try interpreter.step()
        return try interpreter.construct(syntax, constructor: constructor, arguments: values)
    }
}

extension JSInterpreter {
    @inline(__always)
    fileprivate func call(
        _ function: JSValue,
        _ receiver: JSValue,
        _ arguments: JSCompiledArguments,
        _ frame: JSFramePointer,
        describedBy callee: JSCompiledCallee
    ) throws -> JSValue {
        if case .object(let object) = function {
            return try call(object: object, receiver, arguments, frame, describedBy: callee)
        }
        return try callWithList(function, receiver, arguments, frame, describedBy: callee)
    }

    @inline(__always)
    fileprivate func call(
        object: JSObject,
        _ receiver: JSValue,
        _ arguments: JSCompiledArguments,
        _ frame: JSFramePointer,
        describedBy callee: JSCompiledCallee
    ) throws -> JSValue {
        if arguments.spreads == nil, let nodeRaw = object.userNodeRaw, let closureRaw = object.userClosureRaw
        {
            // `function` keeps its node, code and closure alive for the call.
            let node = Unmanaged<JSFunctionNode>.fromOpaque(nodeRaw)
            let closure = Unmanaged<JSScope>.fromOpaque(closureRaw)
            if let code = node._withUnsafeGuaranteedRef({ directCode(for: $0) }),
                !closure._withUnsafeGuaranteedRef({ $0.hasWith })
            {
                return try code._withUnsafeGuaranteedRef { code in
                    try node._withUnsafeGuaranteedRef { node in
                        try closure._withUnsafeGuaranteedRef { closure in
                            try call(
                                code,
                                node: node,
                                closure: closure,
                                function: object,
                                receiver,
                                arguments,
                                frame
                            )
                        }
                    }
                }
            }
        }
        return try callWithList(.object(object), receiver, arguments, frame, describedBy: callee)
    }

    /// The code of a function that takes its arguments in registers.
    @inline(__always)
    func directCode(for node: JSFunctionNode) -> Unmanaged<JSCompiledFunction>? {
        if let raw = node.directCodeRaw { return Unmanaged.fromOpaque(raw) }
        return compiledDirectCode(for: node)
    }

    /// Compiles `node` on its first call.
    @inline(never)
    private func compiledDirectCode(for node: JSFunctionNode) -> Unmanaged<JSCompiledFunction>? {
        guard node.kind == .normal, node.compiledRaw == nil, compiledCode(for: node) != nil else {
            return nil
        }
        return node.directCodeRaw.map { Unmanaged.fromOpaque($0) }
    }

    /// Evaluates the arguments into the registers of the function they are for.
    @inline(__always)
    private func call(
        _ code: JSCompiledFunction,
        node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        _ receiver: JSValue,
        _ arguments: JSCompiledArguments,
        _ frame: JSFramePointer
    ) throws -> JSValue {
        let state = executionState
        let count = code.registerCount
        let registers = state.pointee.registerStack.reserve(count)
        do {
            for index in 0..<arguments.operands.count {
                let value = try arguments.value(index, self, frame)
                if index < code.parameterCount { (registers + index).initialize(to: value) }
            }
            let result = try enter(
                code,
                node: node,
                registers: registers,
                closure: closure,
                function: function,
                this: receiver,
                arguments: nil,
                newTarget: nil
            )
            state.pointee.registerStack.release(registers, count: count)
            return result
        } catch {
            state.pointee.registerStack.release(registers, count: count)
            throw error
        }
    }

    @inline(never)
    private func callWithList(
        _ function: JSValue,
        _ receiver: JSValue,
        _ arguments: JSCompiledArguments,
        _ frame: JSFramePointer,
        describedBy callee: JSCompiledCallee
    ) throws -> JSValue {
        if let pattern = arguments.pattern, let result = try matchLiteral(function, receiver, pattern) {
            return result
        }
        if case .object(let method) = function, method === arrayPush, case .object(let array) = receiver,
            arguments.spreads == nil, arguments.operands.count == 1
        {
            let value = try arguments.operands.value(0, self, frame)
            try checkStack()
            if appendElement(value, to: array) { return .number(Double(array.arrayLength)) }
            return try call(function, this: receiver, [value])
        }
        let values = try arguments.values(self, frame)
        if case .object(let object) = function, case .builtin(let body, _, _) = object.callable {
            try checkStack()
            return try body(self, receiver, values, nil)
        }
        guard JSInterpreter.isCallable(function) else {
            throw JSError.type("\(JSInterpreter.describe(callee.syntax)) is not a function")
        }
        return try call(function, this: receiver, values)
    }
}
