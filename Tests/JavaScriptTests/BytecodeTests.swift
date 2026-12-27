import Testing

@testable import JavaScript

@Suite("Bytecode")
struct BytecodeTests {
    private func finish(_ assembler: JSBytecodeAssembler, registerCount: Int) -> JSBytecode {
        var assembler = assembler
        return assembler.finish(
            name: nil,
            strict: true,
            referrer: nil,
            registerCount: registerCount,
            parameterCount: 0
        )
    }

    private func code(
        _ words: [Int32],
        _ constants: [JSValue],
        _ tables: JSCodeTables = JSCodeTables(),
        registerCount: Int
    ) -> JSBytecode {
        JSBytecode(
            name: nil,
            strict: true,
            referrer: nil,
            words: words,
            constants: constants,
            tables: tables,
            registerCount: registerCount,
            parameterCount: 0
        )
    }

    @Test("The disassembly shows registers, constants and the targets of jumps")
    func disassembly() {
        var assembler = JSBytecodeAssembler()
        let body = assembler.makeLabel()
        let end = assembler.makeLabel()
        assembler.emit(.loadConstant, .register(1), .constant(.number(0)))
        assembler.emit(.jumpIfNotLess, .register(1), .register(0), .label(end))
        assembler.bind(body)
        assembler.emit(.addNumber, .register(1), .register(1), .constant(.number(2.5)))
        assembler.emit(.jumpIfNotLess, .register(1), .register(0), .label(end))
        assembler.emit(.loop, .label(body), .cost(3))
        assembler.bind(end)
        assembler.emit(.strictlyEqual, .register(1), .register(-1), .register(-2))
        assembler.emit(.getNamed, .register(0), .register(-1), .name("size", nil), .cache)
        assembler.emit(.setNamed, .register(1), .name("width", nil), .register(0), .cache)
        assembler.emit(.getNamed, .register(0), .register(0), .name("size", nil), .cache)
        assembler.emit(.newArray, .register(0), .register(0), .count(2))
        assembler.emit(.callMethod, .register(1), .register(0), .arguments(3))
        assembler.emit(.throwUninitialized, .constant(.string("name")))
        let code = finish(assembler, registerCount: 5)
        #expect(
            code.disassembly == """
                0: loadConstant r1, 0
                3: jumpIfNotLess r1, r0, -> 18
                7: addNumber r1, r1, 2.5
                11: jumpIfNotLess r1, r0, -> 18
                15: loop -> 7, 3 steps
                18: strictlyEqual r1, this, function
                22: getNamed r0, this, .size, read 0
                27: setNamed r1, .width, r0, write 0
                32: getNamed r0, r0, .size, read 1
                37: newArray r0, r0, 2
                41: callMethod r1, r0, 3 arguments
                45: throwUninitialized "name"
                """
        )
    }

    @Test("Equal constants are stored once, except for zeros of different sign")
    func constants() {
        var assembler = JSBytecodeAssembler()
        for value: JSValue in [
            .number(1), .number(1), .number(0), .number(-0.0), .number(.nan), .number(.nan), .string("a"),
            .string("a"), .string("b"),
        ] {
            assembler.emit(.loadConstant, .register(0), .constant(value))
        }
        assembler.emit(.return, .register(0))
        #expect(finish(assembler, registerCount: 1).constantCount == 6)
    }

    @Test("Every instruction can be written, checked and read back", arguments: JSOpcode.allCases)
    func instruction(_ opcode: JSOpcode) throws {
        let property = JSPropertyNode(key: .fixed("a"), kind: .value, value: .literal(.null))
        let context = JSContext()
        guard case .object(let function) = try context.evaluate("() => /a/") else { return }
        let node = try #require(function.scriptFunction).node.takeUnretainedValue()
        guard case .return(.regExp(let pattern)?)? = node.body.first else { return }
        let tables = JSCodeTables(
            names: [JSPropertyName(text: "a", packed: nil)],
            properties: [property],
            plans: [try #require(JSObjectPlan([property]))],
            functions: [node],
            patterns: [pattern],
            expressions: [.newTarget],
            templates: [JSTemplateSite(cooked: ["a"], raw: ["a"])],
            blocks: [JSBlockEnvironment(names: JSEnvironmentLayout(), layout: JSLayoutToken())],
            variables: [JSEnvironmentSite(cache: JSEnvironmentCache(nil), identifier: JSIdentifier("a"))],
            // A table of each kind without entries, which sends every value to the next instruction.
            jumpTables: [0, 0, 3, 0, 3],
            readCacheCount: 1,
            writeCacheCount: 1
        )
        // A target on both sides, for the instructions that jump, and a record for those that need one.
        let usesRecord = opcode == .popScope || opcode == .copyScope
        let start = [Int32((usesRecord ? JSOpcode.pushScope : .loadNull).rawValue), 0]
        let length = Int32(opcode.format.length)
        let operands = opcode.format.operands.map { kind -> Int32 in
            switch kind {
            case .source, .destination, .update, .window, .pair: JSBytecode.operand(ofValue: 0)
            case .constant, .number, .name, .property, .plan, .function, .pattern, .readCache, .writeCache,
                .variable, .block, .expression, .template:
                0
            case .table: opcode == .switchInteger ? 0 : 3
            case .arguments: 1
            case .jump: length
            case .backJump: -2
            // A delegation keeps the two registers of its iterator.
            case .cost, .count: opcode == .yieldStar ? 2 : 1
            }
        }
        let code = code(
            start + [Int32(opcode.rawValue)] + operands + [Int32(JSOpcode.return.rawValue), 0],
            [.number(1)],
            tables,
            registerCount: 3
        )
        #expect(code.defect == nil)
        let instruction = try #require(code.instruction(at: 2))
        #expect(instruction.opcode == opcode)
        #expect(code.disassembly.split(separator: "\n").count == 3)
    }

    struct Defect: @unchecked Sendable, CustomTestStringConvertible {
        let words: [Int32]
        var constants: [JSValue] = []
        var registers = 2
        var tables: [Int32] = []
        var handlers: [JSExceptionHandler] = []
        let message: String

        var testDescription: String { message }
    }

    private static func word(_ opcode: JSOpcode) -> Int32 { Int32(opcode.rawValue) }
    private static let register = JSBytecode.operand(ofValue: 1)

    @Test("Code that one way reaches with another number of records is rejected")
    func unbalancedRecords() {
        var tables = JSCodeTables()
        tables.blocks = [JSBlockEnvironment(names: JSEnvironmentLayout(), layout: JSLayoutToken())]
        let code = code(
            [Self.word(.jumpIfTrue), 0, 5, Self.word(.pushScope), 0, Self.word(.return), 0],
            [],
            tables,
            registerCount: 1
        )
        #expect(code.defect == "word 5: runs in 0 or in 1 records")
    }

    @Test(
        "Code that breaks a rule of the instruction set is rejected",
        arguments: [
            Defect(words: [], message: "the code runs past its end"),
            Defect(words: [word(.loadNull), 0], message: "the code runs past its end"),
            Defect(words: [255], message: "word 0 does not start an instruction"),
            Defect(words: [word(.return) + 256, 0], message: "word 0 does not start an instruction"),
            Defect(
                words: [word(.loadNull), 0, word(.return)],
                message: "word 2 does not start an instruction"
            ),
            Defect(
                words: [word(.return), register * 2],
                message: "word 0: operand 0 of return is not a register it can use"
            ),
            Defect(
                words: [word(.return), register + 1],
                message: "word 0: operand 0 of return is not a register it can use"
            ),
            Defect(
                words: [word(.loadNull), register * -2, word(.return), 0],
                message: "word 0: operand 0 of loadNull is not a register it can use"
            ),
            Defect(
                words: [word(.throwUninitialized), 1],
                constants: [.string("name")],
                message: "word 0: operand 0 of throwUninitialized is not a constant"
            ),
            Defect(
                words: [word(.addNumber), 0, 0, 0, word(.return), 0],
                constants: [.string("1")],
                message: "word 0: operand 2 of addNumber is not a number"
            ),
            Defect(
                words: [word(.return), 0],
                constants: [.object(JSObject())],
                message: "constant 0 is an object"
            ),
            Defect(words: [word(.jump), 0], message: "word 0: operand 0 of jump does not jump forward"),
            Defect(words: [word(.loop), 1, 1], message: "word 0: operand 0 of loop does not jump back"),
            Defect(words: [word(.loop), 0, 0], message: "word 0: operand 1 of loop charges nothing"),
            Defect(
                words: [word(.newArray), 0, register, 2, word(.return), 0],
                message: "word 0: the window of newArray ends after the registers"
            ),
            Defect(
                words: [word(.call), 0, 0, 1, word(.return), 0],
                message: "word 0: the window of call ends after the registers"
            ),
            Defect(
                words: [word(.call), register * 2, 0, 1, word(.return), 0],
                registers: 3,
                message: "word 0: the value of call replaces an argument"
            ),
            Defect(
                words: [word(.appendHoles), 0, -1, word(.return), 0],
                message: "word 0: operand 1 of appendHoles is negative"
            ),
            Defect(
                words: [word(.getNamed), 0, 0, 0, 0, word(.return), 0],
                message: "word 0: operand 2 of getNamed is not a name"
            ),
            Defect(
                words: [word(.newFunction), 0, 0, word(.return), 0],
                message: "word 0: operand 1 of newFunction is not a function"
            ),
            Defect(
                words: [word(.popScope), word(.return), 0],
                message: "word 0: popScope has no record"
            ),
            Defect(
                words: [word(.getVariable), 0, 1, word(.return), 0],
                message: "word 0: operand 1 of getVariable is not a variable"
            ),
            Defect(
                words: [word(.jump), 3, word(.return), 0],
                message: "word 0: the target 3 is not an instruction"
            ),
            Defect(
                words: [word(.jump), 4, word(.return), 0],
                message: "word 0: the target 4 is not an instruction"
            ),
            Defect(
                words: [word(.endFinally), register, word(.return), 0],
                message: "word 0: operand 0 of endFinally is not two registers it can use"
            ),
            Defect(
                words: [word(.switchInteger), 0, 0, word(.return), 0],
                message: "word 0: the table of switchInteger is not complete"
            ),
            Defect(
                words: [word(.switchInteger), 0, 0, word(.return), 0],
                tables: [0, 1, 3],
                message: "word 0: the table of switchInteger is not complete"
            ),
            Defect(
                words: [word(.switchNumber), 0, 0, word(.return), 0],
                tables: [1, 3, 0, 0, 4],
                message: "word 0: the target 4 is not an instruction"
            ),
            Defect(
                words: [word(.loadNull), 0, word(.switchNumber), 0, 0, word(.return), 0],
                tables: [1, 3, 0, 0, -2],
                message: "word 2: switchNumber does not jump forward"
            ),
            Defect(
                words: [word(.loadNull), 0, word(.return), 0],
                handlers: [
                    JSExceptionHandler(start: 0, end: 3, target: 2, register: 0, scopeDepth: 0, kind: .catch)
                ],
                message: "handler 0: its range does not hold whole instructions"
            ),
            Defect(
                words: [word(.loadNull), 0, word(.return), 0],
                handlers: [
                    JSExceptionHandler(start: 0, end: 2, target: 3, register: 0, scopeDepth: 0, kind: .catch)
                ],
                message: "handler 0: the target 3 is not an instruction"
            ),
            Defect(
                words: [word(.loadNull), 0, word(.return), 0],
                handlers: [
                    JSExceptionHandler(
                        start: 0,
                        end: 2,
                        target: 2,
                        register: register,
                        scopeDepth: 0,
                        kind: .finally
                    )
                ],
                message: "handler 0: its register is not two registers it can use"
            ),
            Defect(
                words: [word(.loadNull), 0, word(.return), 0],
                handlers: [
                    JSExceptionHandler(start: 0, end: 2, target: 2, register: 0, scopeDepth: 1, kind: .catch)
                ],
                message: "word 2: runs in 1 or in 0 records"
            ),
        ]
    )
    func defects(_ defect: Defect) {
        var tables = JSCodeTables()
        tables.jumpTables = defect.tables
        tables.handlers = defect.handlers
        let code = code(defect.words, defect.constants, tables, registerCount: defect.registers)
        #expect(code.defect == defect.message)
    }

    @Test("The tables of a switch and the handlers of a function are written with their labels")
    func tablesAndHandlers() throws {
        var assembler = JSBytecodeAssembler()
        let labels = (0..<4).map { _ in assembler.makeLabel() }
        assembler.bind(labels[0])
        assembler.emit(
            .switchInteger,
            .register(0),
            .integerTable(low: -1, [labels[2], nil, labels[1]], otherwise: labels[3])
        )
        assembler.bind(labels[1])
        assembler.emit(
            .switchNumber,
            .register(0),
            .numberTable([(2.5, labels[3]), (-0.0, labels[2])], otherwise: labels[2])
        )
        assembler.bind(labels[2])
        assembler.emit(.loadNull, .register(0))
        assembler.bind(labels[3])
        assembler.emit(.return, .register(0))
        assembler.addHandler(.close, from: labels[2], to: labels[2], register: 0, scopeDepth: 0)
        assembler.addHandler(
            .finally,
            from: labels[0],
            to: labels[2],
            target: labels[3],
            register: 0,
            scopeDepth: 0
        )
        let code = finish(assembler, registerCount: 2)
        #expect(code.defect == nil)
        // The distances count from the instruction. The numbers of the second table are in ascending order.
        #expect(Array(UnsafeBufferPointer(start: code.jumpTables.start, count: 6)) == [-1, 3, 8, 6, 8, 3])
        #expect(code.jumpTables.start[6] == 2 && code.jumpTables.start[7] == 3)
        #expect(code.jumpTables.start[10] == 3 && code.jumpTables.start[13] == 5)
        #expect(code.targets(of: try #require(code.instruction(at: 3))) == [6, 6, 8])
        // A handler without an instruction in its range is left out.
        #expect(code.disassembly.hasSuffix("8: return r0\n0..<6: finally r0 -> 8"))
    }
}
