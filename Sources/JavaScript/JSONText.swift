import Foundation

extension JSTextView {
    /// The first index at `start` or later of a quote, a backslash or a control character, or the end. In
    /// JSON every other character of a string stands for itself.
    @inline(__always)
    func endOfPlainText(from start: Int) -> Int {
        var index = start
        guard let narrow else {
            while index < count {
                let unit = self[index]
                if unit < 0x20 || unit == 0x22 || unit == 0x5C { return index }
                index += 1
            }
            return count
        }
        let bytes = UnsafeRawPointer(narrow)
        while index + 8 <= count {
            let found = Self.specialBytes(bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self))
            if found != 0 { return index + found.trailingZeroBitCount / 8 }
            index += 8
        }
        while index < count {
            let byte = narrow[index]
            if byte < 0x20 || byte == 0x22 || byte == 0x5C { return index }
            index += 1
        }
        return count
    }

    /// Has the high bit set in the lowest of the ASCII bytes that JSON escapes, and in none below it.
    @inline(__always)
    static func specialBytes(_ word: UInt64) -> UInt64 {
        let word = word.littleEndian
        let ones: UInt64 = 0x0101_0101_0101_0101
        let quotes = word ^ 0x2222_2222_2222_2222
        let backslashes = word ^ 0x5C5C_5C5C_5C5C_5C5C
        return ((quotes &- ones) | (backslashes &- ones) | (word &- 0x2020_2020_2020_2020))
            & 0x8080_8080_8080_8080
    }

    /// Whether the text goes on with a short name and a quote at an index.
    @inline(__always)
    fileprivate func hasName(_ name: JSString, at index: Int) -> Bool {
        let end = index + name.length
        guard end < count, self[end] == 0x22 else { return false }
        if let narrow, let words = name.packedWords, index + 16 <= count {
            let start = UnsafeRawPointer(narrow + index)
            let low = UInt64(littleEndian: start.loadUnaligned(as: UInt64.self))
            if words.length <= 8 {
                return (low ^ words.word0) &<< UInt64(64 - Int(words.length) * 8) == 0 || words.length == 0
            }
            let high = UInt64(littleEndian: start.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            return low == words.word0 && (high ^ words.word1) &<< UInt64(128 - Int(words.length) * 8) == 0
        }
        return name.withView { contains($0, at: index) }
    }
}

extension JSTextBuffer {
    /// `QuoteJSONString`.
    mutating func append(quoted text: JSString) {
        append(byte: 0x22)
        if let words = text.packedWords {
            // The bytes behind the text are zeros, which count as control characters.
            let count = Int(words.length)
            let low = JSTextView.specialBytes(words.word0)
            let first = low != 0 ? low.trailingZeroBitCount / 8 : 8
            let high = JSTextView.specialBytes(words.word1)
            if first >= count || first == 8 && 8 + high.trailingZeroBitCount / 8 >= count {
                append(words.word0, words.word1, count)
                return append(byte: 0x22)
            }
        }
        text.withView { append(escaping: $0) }
        append(byte: 0x22)
    }

    private mutating func append(escaping view: JSTextView) {
        var start = 0
        while true {
            let end = view.endOfPlainText(from: start)
            if view.wide == nil { append(view, from: start, to: end) } else { appendWide(view, start, end) }
            guard end < view.count else { return }
            let unit = view[end]
            append(byte: 0x5C)
            switch unit {
            case 0x22, 0x5C: append(byte: UInt8(unit))
            case 0x08: append(byte: 0x62)
            case 0x09: append(byte: 0x74)
            case 0x0A: append(byte: 0x6E)
            case 0x0C: append(byte: 0x66)
            case 0x0D: append(byte: 0x72)
            default: append(hexadecimal: unit)
            }
            start = end + 1
        }
    }

    /// Adds `u` and four digits.
    private mutating func append(hexadecimal unit: UInt32) {
        append(byte: 0x75)
        for shift in stride(from: UInt32(12), through: 0, by: -4) {
            let digit = unit >> shift & 15
            append(byte: UInt8(truncatingIfNeeded: digit < 10 ? 0x30 + digit : 0x57 + digit))
        }
    }

    /// Adds plain characters, and an escape for each surrogate without a partner.
    private mutating func appendWide(_ view: JSTextView, _ start: Int, _ end: Int) {
        var plain = start
        var index = start
        while index < end {
            let unit = view[index]
            guard unit & 0xF800 == 0xD800 else {
                index += 1
                continue
            }
            let length = view.codePoint(at: index).length
            if length == 1 {
                append(view, from: plain, to: index)
                append(byte: 0x5C)
                append(hexadecimal: unit)
                plain = index + 1
            }
            index += length
        }
        append(view, from: plain, to: end)
    }
}

/// Memory for reading and writing JSON, which an interpreter keeps for the next text.
final class JSONWorkspace {
    fileprivate var stack = UnsafeMutablePointer<JSValue>.allocate(capacity: 32)
    fileprivate var capacity = 32
    /// The containers around the one that is being read.
    fileprivate var containers: [JSONParser.Container] = []
    /// The shape of the last object at each of the first depths.
    fileprivate var shapes: [JSShape?] = []
    /// The objects that contain the value which is being written.
    fileprivate var path: [Unmanaged<JSObject>] = []

    deinit { stack.deallocate() }
}

/// The original values and source offsets for a parse with a reviver. Children
/// point into a flat list so discarding even a deeply nested input is iterative.
final class JSONParseRecords {
    struct Record {
        let start: Int
        var end = 0
        var value: JSValue = .undefined
        var elements: [Int] = []
        var entries: [JSString: Int] = [:]
    }

    let text: JSString
    let reviver: JSValue
    private var records: [Record] = []
    private var path: [Int] = []

    init(text: JSString, reviver: JSValue) {
        self.text = text
        self.reviver = reviver
    }

    func matching(_ index: Int?, value: JSValue) -> Int? {
        guard let index, JSInterpreter.sameValue(records[index].value, value) else { return nil }
        return index
    }

    func element(of index: Int?, at position: Int) -> Int? {
        guard let index, position >= 0, position < records[index].elements.count else { return nil }
        return records[index].elements[position]
    }

    func entry(of index: Int?, for key: JSString) -> Int? {
        guard let index else { return nil }
        return records[index].entries[key]
    }

    func source(of index: Int) -> JSString {
        text.substring(records[index].start, records[index].end)
    }

    fileprivate func begin(at start: Int, key: JSString?) {
        let index = records.count
        if let parent = path.last {
            if let key {
                // Only the final occurrence of a duplicate key survives.
                records[parent].entries[key] = index
            } else {
                records[parent].elements.append(index)
            }
        }
        records.append(Record(start: start))
        path.append(index)
    }

    fileprivate func finish(_ value: JSValue, at end: Int) {
        let index = path.removeLast()
        records[index].value = value
        records[index].end = end
    }
}

/// A parser for the JSON grammar of ECMA-404, which is stricter than ECMAScript literals.
///
/// It keeps the containers that are open in a list, so the nesting of the text has no limit. The values
/// of all of them are on one stack, from which a complete container takes its own.
///
/// Objects in one text often have the same names in the same order. While the names of an object are
/// those of the last one that was as deep, they are only compared, and no shape or string is looked up.
struct JSONParser: ~Copyable {
    fileprivate struct Container {
        enum Kind { case document, array, object }

        let kind: Kind
        /// The position of the first value on the stack.
        let start: Int
        /// The shape of an earlier object, as long as this one has the same names.
        var expected: JSShape?
        /// The shape of the members so far, the one with the name read last included, once there is no
        /// expected one.
        var shape: JSShape?
        /// The place of the member whose value comes next, if the object has the name already.
        var repeated: Int?
        /// The object, once its names need a dictionary, and the last name.
        var object: JSObject?
        var name: JSString = ""
    }

    private let view: JSTextView
    private let records: JSONParseRecords?
    private let interpreter: JSInterpreter
    private var index = 0
    private let workspace: JSONWorkspace
    private var stack: UnsafeMutablePointer<JSValue>
    private var count = 0
    private var capacity: Int
    private var container = Container(kind: .document, start: 0)

    /// Takes the workspace of the interpreter until the parser ends.
    init(_ view: JSTextView, interpreter: JSInterpreter, records: JSONParseRecords? = nil) {
        self.records = records
        self.view = view
        self.interpreter = interpreter
        workspace = interpreter.jsonWorkspace.take() ?? JSONWorkspace()
        stack = workspace.stack
        capacity = workspace.capacity
    }

    deinit {
        stack.deinitialize(count: count)
        workspace.stack = stack
        workspace.capacity = capacity
        // The memory for a large text is not kept.
        guard capacity <= 1024, workspace.containers.capacity <= 1024 else { return }
        workspace.containers.removeAll(keepingCapacity: true)
        interpreter.jsonWorkspace = workspace
    }

    private func failure(_ message: String) -> JSThrow {
        JSThrow(value: .object(interpreter.makeError("SyntaxError", "JSON: \(message) at offset \(index)")))
    }

    @inline(__always)
    private mutating func skipWhitespace() {
        while index < view.count {
            let unit = view[index]
            guard unit <= 0x20, unit == 0x20 || unit == 0x0A || unit == 0x0D || unit == 0x09 else { return }
            index += 1
        }
    }

    /// The next character, which stays the next one. 0 at the end.
    @inline(__always)
    private var current: UInt32 { index < view.count ? view[index] : 0 }

    @inline(__always)
    private mutating func push(_ value: consuming JSValue) {
        if count == capacity { grow() }
        (stack + count).initialize(to: value)
        count += 1
    }

    @inline(never)
    private mutating func grow() {
        let larger = UnsafeMutablePointer<JSValue>.allocate(capacity: capacity * 2)
        larger.moveInitialize(from: stack, count: count)
        stack.deallocate()
        stack = larger
        capacity *= 2
    }

    // MARK: Containers

    mutating func parse() throws -> JSValue {
        while true {
            try interpreter.step()
            skipWhitespace()
            guard index < view.count else { throw failure("unexpected end of input") }
            records?.begin(at: index, key: container.kind == .object ? container.name : nil)
            var value: JSValue
            switch view[index] {
            case 0x7B:  // {
                open(.object)
                if current != 0x7D {
                    try parseName()
                    continue
                }
                index += 1
                value = closeObject()
            case 0x5B:  // [
                open(.array)
                guard current == 0x5D else { continue }
                index += 1
                value = closeArray()
            default: value = try parsePrimitive()
            }
            // The value can complete containers.
            completion: while true {
                records?.finish(value, at: index)
                skipWhitespace()
                switch container.kind {
                case .document:
                    guard index == view.count else { throw failure("unexpected token") }
                    return value
                case .array:
                    push(value)
                    guard index < view.count else { throw failure("unexpected end of input") }
                    if current == 0x2C {
                        index += 1
                        break completion
                    }
                    guard current == 0x5D else { throw failure("expected ',' or ']'") }
                    index += 1
                    value = closeArray()
                case .object:
                    add(value)
                    guard index < view.count else { throw failure("unexpected end of input") }
                    if current == 0x2C {
                        index += 1
                        skipWhitespace()
                        try parseName()
                        break completion
                    }
                    guard current == 0x7D else { throw failure("expected ',' or '}'") }
                    index += 1
                    value = closeObject()
                }
            }
        }
    }

    private mutating func open(_ kind: Container.Kind) {
        index += 1
        workspace.containers.append(container)
        container = Container(kind: kind, start: count)
        if kind == .object, workspace.containers.count <= workspace.shapes.count {
            container.expected = workspace.shapes[workspace.containers.count - 1]
        }
        skipWhitespace()
    }

    private mutating func closeArray() -> JSValue {
        let start = stack + container.start
        let array = interpreter.makeArray()
        array.moveElements(from: start, count: count - container.start)
        count = container.start
        container = workspace.containers.removeLast()
        return .object(array)
    }

    private mutating func closeObject() -> JSValue {
        let object: JSObject
        if let dictionary = container.object {
            object = dictionary
        } else {
            let members = count - container.start
            if container.shape == nil, Int(container.expected?.count ?? 0) != members { leaveExpected() }
            if let shape = container.shape ?? container.expected {
                object = makeObject(shape, members)
                if container.shape != nil, members > 0 { expect(shape) }
            } else {
                object = interpreter.makeObject()
            }
        }
        container = workspace.containers.removeLast()
        return .object(object)
    }

    /// Takes the values of the members so far off the stack.
    private mutating func makeObject(_ shape: JSShape, _ members: Int) -> JSObject {
        guard members > 0 else { return interpreter.makeObject() }
        let slotClass = JSSlotBuffer.sizeClass(for: members)
        let slots = JSSlotBuffer.allocate(slotClass)
        count -= members
        slots.moveInitialize(from: stack + count, count: members)
        return interpreter.makeObject(shape: shape, slots, slotClass)
    }

    /// Notes a shape for the next object at this depth, if its names can be compared with the text. A name
    /// that JSON escapes looks different there.
    private mutating func expect(_ shape: JSShape) {
        let depth = workspace.containers.count - 1
        guard depth < 16 else { return }
        for index in 0..<Int(shape.count) {
            guard case .string(let name) = shape.table.keys[index],
                name.withView({ $0.endOfPlainText(from: 0) == $0.count })
            else { return }
        }
        while workspace.shapes.count <= depth { workspace.shapes.append(nil) }
        workspace.shapes[depth] = shape
    }

    /// Goes on with the shape of the members so far.
    private mutating func leaveExpected() {
        let members = count - container.start
        guard var shape = container.expected else {
            container.shape = interpreter.realm.shapes.root(.ordinary)
            return
        }
        while Int(shape.count) > members, let parent = shape.parent { shape = parent }
        container.shape = shape
        container.expected = nil
    }

    // MARK: Members

    /// Reads a name and the colon behind it.
    private mutating func parseName() throws {
        guard current == 0x22 else { throw failure("expected a string key") }
        if let expected = container.expected {
            let position = count - container.start
            if position < Int(expected.count), case .string(let name) = expected.table.keys[position],
                view.hasName(name, at: index + 1)
            {
                if records != nil { container.name = name }
                index += name.length + 2
                return try parseColon()
            }
        }
        if container.shape == nil, container.object == nil { leaveExpected() }
        let name = try parseString()
        if records != nil { container.name = name }
        note(name)
        try parseColon()
    }

    @inline(__always)
    private mutating func parseColon() throws {
        if current != 0x3A { skipWhitespace() }
        guard current == 0x3A else { throw failure("expected ':'") }
        index += 1
    }

    /// Finds the place for the value of a name that is not the expected one.
    private mutating func note(_ name: JSString) {
        if let shape = container.shape {
            container.repeated = shape.index(of: .string(name))
            if container.repeated != nil { return }
            let next = interpreter.realm.shapes.child(of: shape, .add(.string(name), .plain), origin: .data)
            container.shape = next
            if next != nil { return }
            container.object = makeObject(shape, count - container.start)
        }
        container.name = name
    }

    @inline(__always)
    private mutating func add(_ value: consuming JSValue) {
        if container.expected != nil { return push(value) }
        if let object = container.object {
            object.defineOwn(.string(container.name), JSProperty(slot: .data(value)), origin: .data)
        } else if let position = container.repeated {
            container.repeated = nil
            stack[container.start + position] = value
        } else {
            push(value)
        }
    }

    // MARK: Primitive values

    /// Raw JSON is one primitive token with no surrounding whitespace.
    mutating func validateRawJSON() throws {
        try interpreter.step()
        _ = try parsePrimitive()
        guard index == view.count else { throw failure("unexpected token") }
    }

    @inline(__always)
    private mutating func parsePrimitive() throws -> JSValue {
        switch current {
        case 0x22: return .string(try parseString())
        case 0x74 where consume("true"): return .boolean(true)
        case 0x66 where consume("false"): return .boolean(false)
        case 0x6E where consume("null"): return .null
        default: return .number(try parseNumber())
        }
    }

    /// Those that a `Double` holds exactly.
    private static let powersOfTen: [Double] = [
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17,
        1e18, 1e19, 1e20, 1e21, 1e22,
    ]

    private mutating func consume(_ word: StaticString) -> Bool {
        let length = word.utf8CodeUnitCount
        guard index + length <= view.count,
            (0..<length).allSatisfy({ view[index + $0] == UInt32(word.utf8Start[$0]) })
        else { return false }
        index += length
        return true
    }

    @inline(__always)
    private mutating func parseString() throws -> JSString {
        let start = index + 1
        index = view.endOfPlainText(from: start)
        if current == 0x22 {
            index += 1
            return view.substring(start, index - 1)
        }
        return try parseEscapedString(from: start)
    }

    /// Reads the rest of a string whose first characters stand for themselves.
    private mutating func parseEscapedString(from start: Int) throws -> JSString {
        return try JSTextBuffer.build { text in
            text.append(view, from: start, to: index)
            while true {
                guard index < view.count else { throw failure("unterminated string") }
                let unit = view[index]
                index += 1
                if unit == 0x22 { return text.string }
                guard unit == 0x5C else { throw failure("control character in a string") }
                guard index < view.count else { throw failure("unterminated string") }
                let escape = view[index]
                index += 1
                switch escape {
                case 0x22, 0x5C, 0x2F: text.append(byte: UInt8(escape))
                case 0x62: text.append(byte: 0x08)
                case 0x66: text.append(byte: 0x0C)
                case 0x6E: text.append(byte: 0x0A)
                case 0x72: text.append(byte: 0x0D)
                case 0x74: text.append(byte: 0x09)
                case 0x75:
                    guard let unit = view.hexadecimal(at: index, 4) else {
                        throw failure("invalid unicode escape")
                    }
                    index += 4
                    text.appendCodePoint(unit)
                default: throw failure("invalid escape")
                }
                let end = view.endOfPlainText(from: index)
                text.append(view, from: index, to: end)
                index = end
            }
        }
    }

    @inline(__always)
    private mutating func parseNumber() throws -> Double {
        let start = index
        var magnitude: UInt64 = 0
        /// The digits of `magnitude`, without the zeros that it starts with.
        var digits = 0
        /// Returns false if there is no digit.
        @inline(__always)
        func readDigits(_ view: JSTextView, _ index: inout Int) -> Bool {
            let first = index
            while index < view.count {
                let digit = view[index] &- 0x30
                guard digit < 10 else { break }
                magnitude = magnitude &* 10 &+ UInt64(digit)
                if magnitude != 0 { digits += 1 }
                index += 1
            }
            return index > first
        }
        let isNegative = current == 0x2D
        if isNegative { index += 1 }
        if current == 0x30 {
            index += 1
        } else {
            guard readDigits(view, &index) else { throw failure("unexpected token") }
        }
        var exponent = 0
        var isExact = true
        if current == 0x2E {
            index += 1
            let first = index
            guard readDigits(view, &index) else { throw failure("expected a digit") }
            exponent = first - index
        }
        if current == 0x65 || current == 0x45 {
            index += 1
            if current == 0x2B || current == 0x2D { index += 1 }
            guard readDigits(view, &index) else { throw failure("expected a digit") }
            isExact = false
        }
        // A product or quotient of two exact numbers is rounded once.
        if isExact, digits <= 15, exponent >= -22 {
            let value = Double(magnitude)
            let scaled = exponent == 0 ? value : value / Self.powersOfTen[-exponent]
            return isNegative ? -scaled : scaled
        }
        return view.substring(start, index).withUTF8 {
            JSNumber.decimalPrefix($0, requireWhole: true) ?? .nan
        }
    }
}

/// `JSON.stringify`, which writes everything into one text.
struct JSONWriter: ~Copyable {
    /// Called with the holder of each value.
    var replacer: JSValue?
    /// The names of the properties to write, if there is a list.
    var allowed: [JSString]?
    /// What each level is indented with.
    var gap: JSString = ""

    private let interpreter: JSInterpreter
    private var output = JSTextBuffer()
    /// The objects that contain the next value.
    private var stack: [Unmanaged<JSObject>] = []

    init(_ interpreter: JSInterpreter) { self.interpreter = interpreter }

    /// The text for a value, or nil if it has none.
    mutating func text(for value: JSValue) throws -> JSString? {
        var holder: JSObject?
        if replacer != nil {
            let wrapper = interpreter.makeObject()
            wrapper.defineOwn("", JSProperty(slot: .data(value)))
            holder = wrapper
        }
        guard let value = try resolve(value, holder, { "" }) else { return nil }
        return try JSTextBuffer.build { buffer in
            swap(&output, &buffer)
            // The memory of the buffer ends with this call.
            defer { output = JSTextBuffer() }
            let workspace = interpreter.jsonWorkspace.take() ?? JSONWorkspace()
            swap(&stack, &workspace.path)
            defer {
                if stack.capacity <= 1024 {
                    stack.removeAll(keepingCapacity: true)
                    swap(&stack, &workspace.path)
                    interpreter.jsonWorkspace = workspace
                }
            }
            try write(value)
            return output.string
        }
    }

    /// The first part of `SerializeJSONProperty`: the value that stands for a property. Nil if JSON omits
    /// the property.
    @inline(__always)
    private func resolve(_ value: JSValue, _ holder: JSObject?, _ key: () -> JSString) throws -> JSValue? {
        try interpreter.step()
        if replacer == nil {
            switch value {
            case .null, .boolean, .number, .string: return value
            case .undefined, .symbol: return nil
            case .object, .bigInt: break
            }
        }
        return try resolveSlowly(value, holder, key)
    }

    private func resolveSlowly(_ value: JSValue, _ holder: JSObject?, _ key: () -> JSString) throws
        -> JSValue?
    {
        var value = value
        let toJSON: JSValue
        switch value {
        case .object(let object):
            toJSON = try interpreter.getNamed(object, Self.toJSON, packed: Self.packedToJSON, receiver: value)
        case .bigInt: toJSON = try interpreter.getValue(value, "toJSON")
        default: toJSON = .undefined
        }
        if JSInterpreter.isCallable(toJSON) {
            value = try interpreter.call(toJSON, this: value, [.string(key())])
        }
        if let replacer, let holder {
            let argument = value
            value = try interpreter.callBack(replacer, this: .object(holder), count: 2) {
                $0 == 0 ? .string(key()) : argument
            }
        }
        switch value {
        case .undefined, .symbol: return nil
        case .object(let object):
            let target = try object.checkedViewTarget()
            switch target.kind {
            case .number: return .number(try interpreter.toNumber(value))
            case .string: return .string(try interpreter.toJSString(value))
            case .boolean, .bigInt: return target.primitive ?? value
            default:
                if target !== object, target.extra?.isRawJSON == true { return .object(target) }
                return object.isCallable ? nil : value
            }
        default: return value
        }
    }

    private static let toJSON: JSString = "toJSON"
    private static let packedToJSON = toJSON.packedASCII.unsafelyUnwrapped

    private mutating func write(_ value: JSValue) throws {
        switch value {
        case .string(let text): output.append(quoted: text)
        case .number(let number):
            if number.isFinite { output.append(number) } else { append("null") }
        case .boolean(let flag): append(flag ? "true" : "false")
        case .object(let object):
            if object.extra?.isRawJSON == true,
                case .data(.string(let raw)) = object.ownProperty("rawJSON")?.slot
            {
                output.append(contentsOf: raw)
            } else {
                return try write(object)
            }
        case .bigInt: throw JSError.type("cannot serialize a BigInt as JSON")
        default: append("null")
        }
        try checkLength()
    }

    @inline(__always)
    private func checkLength() throws {
        guard output.byteCount <= JSInterpreter.maximumMaterializedBytes else {
            throw JSError.range("invalid string length")
        }
    }

    @inline(__always)
    private mutating func append(_ text: StaticString) {
        output.append(ascii: UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount))
    }

    /// Starts a line if there is something to indent it with.
    @inline(__always)
    private mutating func appendNewline(_ depth: Int) {
        guard !gap.isEmpty else { return }
        output.append(byte: 0x0A)
        for _ in 0..<depth { output.append(contentsOf: gap) }
    }

    private mutating func write(_ object: JSObject) throws {
        try interpreter.checkStack()
        let reference = Unmanaged.passUnretained(object)
        guard !stack.contains(where: { $0.toOpaque() == reference.toOpaque() }) else {
            throw JSError.type("cannot convert a cyclic structure to JSON")
        }
        stack.append(reference)
        let isArray = object.isProxy ? try interpreter.isArray(.object(object)) : object.kind == .array
        output.append(byte: isArray ? 0x5B : 0x7B)
        let hasMembers = try isArray ? writeElements(object) : writeProperties(object)
        stack.removeLast()
        if hasMembers { appendNewline(stack.count) }
        output.append(byte: isArray ? 0x5D : 0x7D)
        try checkLength()
    }

    private mutating func writeElements(_ object: JSObject) throws -> Bool {
        let count = Int(try interpreter.lengthOfArrayLike(object))
        for index in 0..<count {
            if index > 0 { output.append(byte: 0x2C) }
            appendNewline(stack.count)
            let value = try interpreter.element(of: object, at: Double(index))
            let resolved = try resolve(value, object) { JSNumber.text(from: Double(index)) }
            try write(resolved ?? .null)
        }
        return count > 0
    }

    private mutating func writeProperties(_ object: JSObject) throws -> Bool {
        var isEmpty = true
        guard allowed == nil, object.kind == .ordinary, object.storesEveryNamedProperty,
            object.hostOperations == nil, object.hasOnlySharedNames
        else {
            for name in try allowed ?? interpreter.enumerableKeys(of: object) {
                let value = try interpreter.get(object, .string(name))
                try write(value, name, of: object, &isEmpty)
            }
            return !isEmpty
        }
        // A shared shape does not change. The object can get another one while its values are written,
        // and then the rest of the names are looked up.
        let shape = object.shape
        for index in 0..<Int(shape.count) {
            guard case .string(let name) = shape.table.keys[index] else { continue }
            let property = shape.table.properties[index]
            guard property.attributes.contains(.enumerable) else { continue }
            let value =
                object.shape === shape && property.attributes.isData
                ? object.cachedValue(at: property.slot) : try interpreter.get(object, .string(name))
            try write(value, name, of: object, &isEmpty)
        }
        return !isEmpty
    }

    @inline(__always)
    private mutating func write(
        _ value: JSValue,
        _ name: JSString,
        of object: JSObject,
        _ isEmpty: inout Bool
    ) throws {
        guard let value = try resolve(value, object, { name }) else { return }
        if !isEmpty { output.append(byte: 0x2C) }
        isEmpty = false
        appendNewline(stack.count)
        output.append(quoted: name)
        output.append(byte: 0x3A)
        if !gap.isEmpty { output.append(byte: 0x20) }
        try write(value)
    }
}

extension JSObject {
    /// Whether the order of the names is that of a shape which other objects share, and each has a value.
    var hasOnlySharedNames: Bool {
        let flags = shape.flags
        return !flags.contains(.dictionary) && !flags.contains(.mayHoldIndexKeys) && !flags.contains(.hasLazy)
    }
}
