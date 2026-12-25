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
        return (try name.read(base, interpreter), base)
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

/// Emptied argument lists of calls to built-in functions, for the next such calls.
///
/// They lie in memory of their own, where taking one out is a move. An array of arrays would check on
/// every call that nothing else refers to it.
final class JSArgumentLists {
    /// Calls nest as deep as the script recurses. The lists of the outermost ones serve the calls that
    /// follow, and deeper ones allocate theirs.
    private static let capacity = 8
    private let lists = UnsafeMutablePointer<[JSValue]>.allocate(capacity: capacity)
    private var count = 0

    deinit {
        removeAll()
        lists.deallocate()
    }

    @inline(__always)
    func take() -> [JSValue] {
        if count == 0 { return [] }
        count -= 1
        return (lists + count).move()
    }

    /// Keeps the storage of an argument list for a later call. A function that kept the list
    /// has a copy, which emptying this one leaves alone.
    @inline(__always)
    func recycle(_ values: inout [JSValue]) {
        // Removing them one by one is the way that stays out of the generic code of arrays.
        while !values.isEmpty { values.removeLast() }
        guard count < Self.capacity else { return }
        (lists + count).initialize(to: values)
        count += 1
    }

    func removeAll() {
        lists.deinitialize(count: count)
        count = 0
    }
}

/// The operands of a call or construction.
final class JSCompiledArguments {
    let operands: JSNodeList<JSCompiledExpression>
    /// Which operands are spread, or nil when none is.
    let spreads: [Bool]?
    /// The only operand when it is a regular expression literal.
    let pattern: JSExpression?
    /// The elements of the last operand when it is an array literal without holes or spread
    /// elements. A call that only passes the elements on needs no array for them.
    let lastElements: JSNodeList<JSCompiledExpression>?
    /// What each operand is, for evaluating it in place.
    private let kinds: [JSOperand]

    init(_ operands: [JSCompiledExpression], spreads: [Bool]?, pattern: JSExpression?) {
        self.operands = JSNodeList(operands)
        kinds = operands.map { JSOperand($0) }
        self.spreads = spreads
        self.pattern = pattern
        lastElements = spreads == nil ? (operands.last as? JSArrayLiteral)?.operands : nil
    }

    @inline(__always)
    func value(_ index: Int, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try kinds[index].value(interpreter, frame)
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
        // The call holds the function while its arguments and its body run. The function is
        // read through its class: reading it in place makes this method too large for the
        // entry below to be inlined, and a call then takes two native frames.
        let function: JSObject
        if let object = self.function.storage(interpreter, frame)?.unretainedObject {
            function = object.takeUnretainedValue()
            // Reading the variable ran no code, so the step before it and the one after it
            // are taken together.
            try interpreter.charge(2)
        } else {
            try interpreter.step()
            let value = try self.function.value(interpreter, frame)
            try interpreter.step()
            guard case .object(let object) = value else {
                let result = try interpreter.callWithList(
                    value,
                    .undefined,
                    arguments,
                    frame,
                    describedBy: callee
                )
                frame.pointee.site = caller
                return result
            }
            function = object
        }
        // Both ways meet here, so that the entry into the function is in this frame once.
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
        // `object` keeps its node, code and closure alive for the call.
        if arguments.spreads == nil,
            let code = try object.enteredCode
                ?? (object.scriptFunction == nil ? nil : enterableCode(of: object))
        {
            return try code._withUnsafeGuaranteedRef { code in
                try run(code, object, count: arguments.operands.count) { registers in
                    for index in 0..<arguments.operands.count {
                        (registers + index).initialize(to: try arguments.value(index, self, frame))
                    }
                    return receiver
                }
            }
        }
        if arguments.spreads == nil, let (node, closure) = object.scriptFunction {
            if let code = try node._withUnsafeGuaranteedRef({ try directCode(for: $0) }),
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
    func directCode(for node: JSFunctionNode) throws -> Unmanaged<JSCode>? {
        if let raw = node.directCodeRaw { return Unmanaged.fromOpaque(raw) }
        return try compiledDirectCode(for: node)
    }

    /// Compiles `node` on its first call.
    @inline(never)
    private func compiledDirectCode(for node: JSFunctionNode) throws -> Unmanaged<JSCode>? {
        guard node.kind == .normal, node.compiledRaw == nil, try compiledCode(for: node) != nil else {
            return nil
        }
        return node.directCodeRaw.map { Unmanaged.fromOpaque($0) }
    }

    /// Evaluates the arguments into the registers of the function they are for.
    @inline(__always)
    private func call(
        _ code: JSCode,
        node: JSFunctionNode,
        closure: JSScope,
        function: JSObject,
        _ receiver: JSValue,
        _ arguments: JSCompiledArguments,
        _ frame: JSFramePointer
    ) throws -> JSValue {
        let state = executionState
        let registers = try state.pointee.frameStack.reserve(code.registerCount)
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
            state.pointee.frameStack.release(registers, count: code.registerCount)
            return result
        } catch {
            state.pointee.frameStack.release(registers, count: code.registerCount)
            throw error
        }
    }

    @inline(never)
    fileprivate func callWithList(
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
        if arguments.spreads == nil, arguments.operands.count > 0, case .object(let object) = function,
            object.asFunction?.forwarding == JSFunction.Forwarding.none, let body = object.builtinBody
        {
            // The function gets a list that an earlier call emptied, where one is at hand.
            var values = argumentLists.take()
            defer { argumentLists.recycle(&values) }
            for index in 0..<arguments.operands.count {
                values.append(try arguments.value(index, self, frame))
            }
            try checkStack()
            return try body(self, receiver, values, nil)
        }
        if case .object(let object) = function, let method = object.asFunction, arguments.spreads == nil,
            let result = try forward(method, receiver, arguments, frame)
        {
            return result
        }
        let values = try arguments.values(self, frame)
        if case .object(let object) = function, let body = object.builtinBody {
            try checkStack()
            return try body(self, receiver, values, nil)
        }
        guard JSInterpreter.isCallable(function) else {
            throw JSError.type("\(JSInterpreter.describe(callee.syntax)) is not a function")
        }
        return try call(function, this: receiver, values)
    }

    // MARK: Forwarded calls

    /// The parts of a function that a call enters with its arguments in registers.
    private struct DirectTarget {
        let code: Unmanaged<JSCode>
        let node: Unmanaged<JSFunctionNode>
        let closure: Unmanaged<JSScope>
    }

    /// `function` keeps the parts alive.
    @inline(__always)
    private func directTarget(_ function: JSObject) throws -> DirectTarget? {
        guard let (node, closure) = function.scriptFunction,
            let code = try node._withUnsafeGuaranteedRef({ try directCode(for: $0) }),
            !closure._withUnsafeGuaranteedRef({ $0.hasWith })
        else { return nil }
        return DirectTarget(code: code, node: node, closure: closure)
    }

    /// Enters `function` after `fill` has put the arguments in its registers. `fill` receives
    /// the registers and the number of them that take arguments, and returns the receiver.
    private func enter(
        _ target: DirectTarget,
        _ function: JSObject,
        fill: (UnsafeMutablePointer<JSValue>, Int) throws -> JSValue
    ) throws -> JSValue {
        try target.code._withUnsafeGuaranteedRef { code in
            let state = executionState
            let registers = try state.pointee.frameStack.reserve(code.registerCount)
            defer { state.pointee.frameStack.release(registers, count: code.registerCount) }
            let this = try fill(registers, code.parameterCount)
            return try target.node._withUnsafeGuaranteedRef { node in
                try target.closure._withUnsafeGuaranteedRef { closure in
                    try enter(
                        code,
                        node: node,
                        registers: registers,
                        closure: closure,
                        function: function,
                        this: this,
                        arguments: nil,
                        newTarget: nil
                    )
                }
            }
        }
    }

    /// Carries out a call of `call`, `apply`, `Reflect.apply` or a bound function, whose only
    /// effect is another call. The operands go into the registers of the function they are
    /// for, in the order the built-in would have received them. Nil when the built-in has
    /// to run, and then no operand has been evaluated.
    private func forward(
        _ method: JSFunction,
        _ receiver: JSValue,
        _ arguments: JSCompiledArguments,
        _ frame: JSFramePointer
    ) throws -> JSValue? {
        let operands = arguments.operands
        switch method.forwarding {
        case .none:
            guard let native = method.native, case .bound(let function, let this) = native.callee,
                let target = try directTarget(function)
            else { return nil }
            // Evaluating an operand can release what the function holds.
            let bound = native.boundArguments
            return try enter(target, function) { registers, parameterCount in
                for index in 0..<min(bound.count, parameterCount) {
                    (registers + index).initialize(to: bound[index])
                }
                for index in 0..<operands.count {
                    let value = try operands.value(index, self, frame)
                    if bound.count + index < parameterCount {
                        (registers + bound.count + index).initialize(to: value)
                    }
                }
                return this
            }
        case .call:
            guard case .object(let function) = receiver else { return nil }
            guard let target = try directTarget(function) else {
                // Another callable takes a list, which needs no copy without its first value.
                guard function.isCallable else { return nil }
                var this = JSValue.undefined
                var rest: [JSValue] = []
                rest.reserveCapacity(max(operands.count - 1, 0))
                for index in 0..<operands.count {
                    let value = try operands.value(index, self, frame)
                    if index == 0 { this = value } else { rest.append(value) }
                }
                try checkStack()
                return try call(receiver, this: this, rest)
            }
            return try enter(target, function) { registers, parameterCount in
                var this = JSValue.undefined
                for index in 0..<operands.count {
                    let value = try operands.value(index, self, frame)
                    if index == 0 {
                        this = value
                    } else if index <= parameterCount {
                        (registers + index - 1).initialize(to: value)
                    }
                }
                return this
            }
        case .apply:
            guard operands.count == 2, case .object(let function) = receiver,
                let target = try directTarget(function)
            else { return nil }
            return try enter(target, function) { registers, parameterCount in
                let this = try operands.value(0, self, frame)
                try spread(arguments, at: 1, into: registers, parameterCount, frame, allowsNullish: true)
                return this
            }
        case .reflectApply:
            guard operands.count == 3 else { return nil }
            let function = try operands.value(0, self, frame)
            let this = try operands.value(1, self, frame)
            guard case .object(let object) = function, let target = try directTarget(object) else {
                let list = try operands.value(2, self, frame)
                try checkStack()
                guard let body = method.builtinBody else {
                    preconditionFailure("Reflect.apply is a built-in")
                }
                return try body(self, receiver, [function, this, list], nil)
            }
            return try enter(target, object) { registers, parameterCount in
                try spread(arguments, at: 2, into: registers, parameterCount, frame, allowsNullish: false)
                return this
            }
        }
    }

    /// Puts the elements of the array-like operand at `index`, which is the last one, into `registers`.
    private func spread(
        _ arguments: JSCompiledArguments,
        at index: Int,
        into registers: UnsafeMutablePointer<JSValue>,
        _ parameterCount: Int,
        _ frame: JSFramePointer,
        allowsNullish: Bool
    ) throws {
        if let elements = arguments.lastElements {
            // The array of the literal would hold these values and nothing could see it.
            for element in 0..<elements.count {
                let value = try elements.value(element, self, frame)
                if element < parameterCount { (registers + element).initialize(to: value) }
            }
            return
        }
        let value = try arguments.value(index, self, frame)
        if allowsNullish, JSInterpreter.isNullish(value) { return }
        let list = try list(fromArrayLike: value)
        for element in 0..<min(list.count, parameterCount) {
            (registers + element).initialize(to: list[element])
        }
    }
}
