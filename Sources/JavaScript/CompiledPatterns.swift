/// Where a pattern stores one value.
enum JSCompiledBinding {
    case initialize(JSInitialization)
    case variable(JSCompiledVariable)
    case member(object: JSCompiledExpression, key: JSCompiledExpression)
    case pattern(JSCompiledPattern)

    /// A target resolved before its value is read, which assignment requires.
    enum Resolved {
        case direct
        case holder(UnsafeMutableRawPointer?)
        case member(JSValue, JSValue)
    }

    @inline(__always)
    func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Resolved {
        switch self {
        case .initialize, .pattern: return .direct
        case .variable(let variable): return .holder(try variable.resolve(interpreter, frame))
        case .member(let object, let key):
            let base = try object.value(interpreter, frame)
            let key = try key.value(interpreter, frame)
            if JSInterpreter.isNullish(base) {
                throw JSError.type("cannot set a property of \(base.description)")
            }
            return .member(base, key)
        }
    }

    @inline(__always)
    func store(
        _ value: JSValue,
        _ resolved: Resolved,
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer
    ) throws {
        switch self {
        case .initialize(let initialization): initialization.store(value, frame)
        case .pattern(let pattern): try pattern.bind(value, interpreter, frame)
        case .variable(let variable):
            guard case .holder(let holder) = resolved else { preconditionFailure("unresolved variable") }
            try variable.write(value, interpreter, frame, holder)
        case .member:
            guard case .member(let base, let key) = resolved else { preconditionFailure("unresolved member") }
            try interpreter.writeElement(base, key, value)
        }
    }

    @inline(__always)
    func assign(_ value: JSValue, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        try store(value, try resolve(interpreter, frame), interpreter, frame)
    }
}

class JSCompiledPattern {
    struct Element {
        let binding: JSCompiledBinding
        let initializer: JSCompiledExpression?

        @inline(__always)
        func bind(
            _ interpreter: JSInterpreter,
            _ frame: JSFramePointer,
            _ read: () throws -> JSValue
        ) throws {
            let resolved = try binding.resolve(interpreter, frame)
            var value = try read()
            if let initializer, case .undefined = value { value = try initializer.value(interpreter, frame) }
            try binding.store(value, resolved, interpreter, frame)
        }
    }

    func bind(_ value: JSValue, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        preconditionFailure("abstract pattern")
    }
}

final class JSObjectPattern: JSCompiledPattern {
    enum Key {
        case named(JSCompiledName)
        case computed(JSCompiledExpression)
    }

    let properties: [(key: Key, element: Element)]
    let rest: JSCompiledBinding?

    init(_ properties: [(key: Key, element: Element)], rest: JSCompiledBinding?) {
        self.properties = properties
        self.rest = rest
    }

    override func bind(_ value: JSValue, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        if JSInterpreter.isNullish(value) {
            throw JSError.type("cannot destructure \(value.description)")
        }
        var used: Set<JSPropertyKey> = []
        for index in 0..<properties.count {
            switch properties[index].key {
            case .named(let name):
                if rest != nil { used.insert(.string(name.name)) }
                try properties[index].element.bind(interpreter, frame) {
                    try name.read(value, interpreter, site: self)
                }
            case .computed(let expression):
                let key = try interpreter.toPropertyKey(try expression.value(interpreter, frame))
                if rest != nil { used.insert(key) }
                try properties[index].element.bind(interpreter, frame) {
                    try interpreter.getValue(value, key)
                }
            }
        }
        guard let rest else { return }
        let resolved = try rest.resolve(interpreter, frame)
        let remainder = interpreter.makeObject()
        try interpreter.copyDataProperties(from: value, to: remainder, excluding: used)
        try rest.store(.object(remainder), resolved, interpreter, frame)
    }
}

final class JSArrayPattern: JSCompiledPattern {
    let elements: [Element?]
    let rest: JSCompiledBinding?
    /// No element runs code between two reads.
    private let isPlain: Bool

    init(_ elements: [Element?], rest: JSCompiledBinding?) {
        self.elements = elements
        self.rest = rest
        isPlain =
            rest == nil
            && elements.allSatisfy { element in
                guard let element else { return true }
                guard element.initializer == nil else { return false }
                switch element.binding {
                case .initialize: return true
                case .variable(let variable):
                    return (variable as? JSRegisterVariable)?.constant == nil
                        && variable is JSRegisterVariable
                case .member, .pattern: return false
                }
            }
    }

    override func bind(_ value: JSValue, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        if isPlain, let array = interpreter.pristineArray(value, reading: elements.count) {
            for index in 0..<elements.count {
                guard let element = elements[index] else { continue }
                let item = index < array.elements.count ? array.elements[index] : .undefined
                try element.binding.assign(item, interpreter, frame)
            }
            return
        }
        let record = try interpreter.getIterator(value)
        try interpreter.closingOnThrow(record) {
            func next() throws -> JSValue? {
                record.done ? nil : try interpreter.iteratorStep(record)
            }
            for index in 0..<elements.count {
                guard let element = elements[index] else {
                    _ = try next()
                    continue
                }
                try element.bind(interpreter, frame) { try next() ?? .undefined }
            }
            guard let rest else { return }
            let resolved = try rest.resolve(interpreter, frame)
            var values: [JSValue] = []
            while let value = try next() { values.append(value) }
            try rest.store(.object(interpreter.makeArray(values)), resolved, interpreter, frame)
        }
        if !record.done { try interpreter.iteratorClose(record) }
    }
}

/// Binds an argument to its parameter, after an optional default value.
final class JSParameterStatement: JSCompiledStatement {
    let register: Int
    let element: JSCompiledPattern.Element

    init(_ register: Int, _ element: JSCompiledPattern.Element) {
        self.register = register
        self.element = element
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        try element.bind(interpreter, frame) { frame.pointee.registers[register] }
        return .normal
    }
}

/// Copies arguments whose parameters closures can reach into the environment record.
final class JSCapturedParameters: JSCompiledStatement {
    let copies: [(register: Int, name: JSIdentifier)]

    init(_ copies: [(register: Int, name: JSIdentifier)]) { self.copies = copies }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        let scope = frame.pointee.environment
        for index in 0..<copies.count {
            var value = frame.pointee.registers[copies[index].register]
            scope.bindValue(named: copies[index].name, &value)
        }
        return .normal
    }
}

/// Collects the arguments from `index` on.
final class JSRestParameter: JSCompiledStatement {
    let index: Int
    let binding: JSCompiledBinding

    init(_ index: Int, _ binding: JSCompiledBinding) {
        self.index = index
        self.binding = binding
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        let values = Array((frame.pointee.arguments?.pointee ?? []).dropFirst(index))
        try binding.assign(.object(interpreter.makeArray(values)), interpreter, frame)
        return .normal
    }
}

final class JSPatternStatement: JSCompiledStatement {
    let pattern: JSCompiledPattern
    let source: JSCompiledExpression

    init(_ pattern: JSCompiledPattern, _ source: JSCompiledExpression) {
        self.pattern = pattern
        self.source = source
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        try pattern.bind(try source.value(interpreter, frame), interpreter, frame)
        return .normal
    }
}
