extension JSExpression {
    var isLeafArgument: Bool {
        switch self {
        case .literal, .identifier, .function, .this, .regExp: true
        default: false
        }
    }

    /// Spread is evaluated by the surrounding list, never as a standalone expression.
    var listOperand: (expression: JSExpression, spread: Bool) {
        if case .spread(let iterable) = self { return (iterable, true) }
        return (self, false)
    }
}

extension JSInterpreter {
    func evaluateArguments(_ operands: JSCallArguments, in scope: JSScope) throws -> [JSValue] {
        if let literals = operands.literals {
            for _ in literals.indices { try step() }
            return literals
        }
        let arguments = operands.expressions
        guard operands.canPassDirectly else { return try evaluateList(arguments, in: scope) }
        // The empty list was handled with the other constant arguments.
        switch arguments.count {
        case 0:
            return []
        case 1:
            return [try evaluateArgument(arguments[0], in: scope)]
        case 2:
            let arg0 = try evaluateArgument(arguments[0], in: scope)
            let arg1 = try evaluateArgument(arguments[1], in: scope)
            return [arg0, arg1]
        case 3:
            let arg0 = try evaluateArgument(arguments[0], in: scope)
            let arg1 = try evaluateArgument(arguments[1], in: scope)
            let arg2 = try evaluateArgument(arguments[2], in: scope)
            return [arg0, arg1, arg2]
        case 4:
            let arg0 = try evaluateArgument(arguments[0], in: scope)
            let arg1 = try evaluateArgument(arguments[1], in: scope)
            let arg2 = try evaluateArgument(arguments[2], in: scope)
            let arg3 = try evaluateArgument(arguments[3], in: scope)
            return [arg0, arg1, arg2, arg3]
        default:
            return try evaluateList(arguments, in: scope)
        }
    }

    /// Evaluate the arguments of a call or construction in order.
    func evaluateList(_ expressions: [JSExpression], in scope: JSScope) throws -> [JSValue] {
        var values: [JSValue] = []
        values.reserveCapacity(expressions.count)
        for expression in expressions {
            let (operand, spread) = expression.listOperand
            let value = try evaluateArgument(operand, in: scope)
            if spread { values.append(contentsOf: try iterate(value)) } else { values.append(value) }
        }
        return values
    }

    /// Nested calls with leaf arguments do not need a list frame.
    /// Deeper calls still use the explicit stack.
    private func evaluateArgument(_ operand: JSExpression, in scope: JSScope) throws -> JSValue {
        if case .call(_, let arguments, _) = operand, arguments.needsListFrame {
            try step()
            return try evaluateListExpression(operand, in: scope)
        }
        return try evaluate(operand, in: scope)
    }

    /// Pending initializers and arguments form a path through the syntax tree.
    /// A nested list does not require another native evaluator activation.
    private struct ListFrame {
        enum Target {
            case array(JSObject, [JSExpression?])
            case object(JSObject, [JSPropertyNode])
            case call(JSExpression, JSValue, JSValue, [JSExpression])
        }

        enum Slot {
            case element, elements
            case property(JSPropertyNode, JSPropertyKey)
            case argument, arguments
        }

        let target: Target
        let position: JSSourcePosition?
        var index = 0
        var arguments: [JSValue] = []
    }

    private func startList(_ expression: JSExpression, at site: JSSourcePosition?, in scope: JSScope) throws
        -> ListFrame
    {
        switch expression {
        case .array(let elements):
            return ListFrame(target: .array(makeArray(), elements), position: site)
        case .object(let properties):
            return ListFrame(target: .object(makeObject(), properties), position: site)
        case .call(let callee, let arguments, let position):
            let (function, receiver) = try at(position) { try evaluateCallee(callee, in: scope) }
            var frame = ListFrame(
                target: .call(callee, function, receiver, arguments.expressions),
                position: position ?? site
            )
            frame.arguments.reserveCapacity(arguments.expressions.count)
            return frame
        default: preconditionFailure("expected an array, object or call")
        }
    }

    func evaluateListExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        var frame = try startList(expression, at: nil, in: scope)
        var parents: [(ListFrame, ListFrame.Slot)] = []
        while true {
            let descended = try at(frame.position) {
                while let (child, slot) = try nextOperand(in: &frame, scope: scope) {
                    switch child {
                    case .array, .object, .call:
                        try step()
                        let next = try startList(child, at: frame.position, in: scope)
                        parents.append((frame, slot))
                        frame = next
                        return true
                    default:
                        try initialize(slot, in: &frame, with: evaluate(child, in: scope))
                    }
                }
                return false
            }
            if descended { continue }
            let value = try at(frame.position) { try finishList(frame, in: scope) }
            guard !parents.isEmpty else { return value }
            // Consume the parent before appending to its argument buffer.
            let slot: ListFrame.Slot
            (frame, slot) = parents.removeLast()
            try at(frame.position) { try initialize(slot, in: &frame, with: value) }
        }
    }

    private func finishList(_ frame: ListFrame, in scope: JSScope) throws -> JSValue {
        switch frame.target {
        case .array(let object, _), .object(let object, _):
            return .object(object)
        case .call(let callee, let function, let receiver, _):
            return try invoke(
                callee,
                function: function,
                this: receiver,
                arguments: frame.arguments,
                in: scope
            )
        }
    }

    /// Compute each key before its value, and exhaust each spread before
    /// visiting the next initializer.
    private func nextOperand(in frame: inout ListFrame, scope: JSScope) throws
        -> (JSExpression, ListFrame.Slot)?
    {
        switch frame.target {
        case .call(_, _, _, let arguments):
            guard frame.index < arguments.count else { return nil }
            let (argument, spread) = arguments[frame.index].listOperand
            frame.index += 1
            return (argument, spread ? .arguments : .argument)
        case .array(let array, let elements):
            while frame.index < elements.count {
                let element = elements[frame.index]
                frame.index += 1
                guard let element else {
                    array.arrayLength += 1
                    continue
                }
                let (value, spread) = element.listOperand
                return (value, spread ? .elements : .element)
            }
            return nil
        case .object(_, let properties):
            guard frame.index < properties.count else { return nil }
            let property = properties[frame.index]
            frame.index += 1
            let key: JSPropertyKey
            switch property.key {
            case .fixed(let name): key = .string(name)
            case .computed(let expression):
                key = try toPropertyKey(try evaluate(expression, in: scope))
            }
            return (property.value, .property(property, key))
        }
    }

    private func initialize(_ slot: ListFrame.Slot, in frame: inout ListFrame, with value: JSValue) throws {
        switch (frame.target, slot) {
        case (.call, .argument):
            frame.arguments.append(value)
        case (.call, .arguments):
            frame.arguments.append(contentsOf: try iterate(value))
        case (.array(let array, _), .element):
            if array.elements.isComplete {
                array.appendElement(value)
            } else {
                array.defineOwn(String(array.arrayLength), JSProperty(slot: .data(value)))
            }
        case (.array(let array, _), .elements):
            for item in try iterate(value) {
                if array.elements.isComplete {
                    array.appendElement(item)
                } else {
                    array.defineOwn(String(array.arrayLength), JSProperty(slot: .data(item)))
                }
            }
        case (.object(let object, _), .property(let property, let key)):
            try define(property, on: object, key: key, value: value)
        default: preconditionFailure("invalid slot for list")
        }
    }

    func define(_ property: JSPropertyNode, on object: JSObject, key: JSPropertyKey, value: JSValue) throws {
        if case .function(let node) = property.value, node.needsHomeObject, case .object(let function) = value
        {
            function.homeObject = object
        }
        if case .computed = property.key, case .object(let function) = value {
            if case .function = property.value, let node = function.asFunction?.node, node.name == nil {
                // `SetFunctionName` for a key that is only known when the literal is evaluated.
                let prefix = property.kind == .getter ? "get " : property.kind == .setter ? "set " : ""
                setFunctionName(function, key: key, prefix: prefix)
            } else if property.kind == .value, case .class(let classNode) = property.value,
                classNode.name == nil
            {
                if !function.overrideLazyFunctionName(JSString(key.functionName)),
                    function.ownProperty(.string("name")) == nil
                {
                    setFunctionName(function, key: key)
                }
            }
        }
        switch property.kind {
        case .value:
            let origin: JSKeyOrigin = if case .computed = property.key { .data } else { .fixed }
            object.defineOwn(key, JSProperty(slot: .data(value)), origin: origin)
        case .prototype:
            switch value {
            case .object(let prototype): object.prototype = prototype
            case .null: object.prototype = nil
            default: break
            }
        case .spread: try copyDataProperties(from: value, to: object)
        case .getter, .setter:
            guard case .object(let function) = value else { return }
            defineAccessor(
                function,
                on: object,
                key: key,
                isGetter: property.kind == .getter,
                enumerable: true
            )
        }
    }
}
