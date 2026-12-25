import Testing

@testable import JavaScript

@Suite("Bytecode")
struct BytecodeTests {
    private func finish(_ assembler: JSBytecodeAssembler, registerCount: Int) -> JSBytecode {
        assembler.finish(
            name: nil,
            strict: true,
            referrer: nil,
            registerCount: registerCount,
            parameterCount: 0
        )
    }

    private func code(_ words: [Int32], _ constants: [JSValue], registerCount: Int) -> JSBytecode {
        JSBytecode(
            name: nil,
            strict: true,
            referrer: nil,
            words: words,
            constants: constants,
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
        assembler.emit(.throwUninitialized, .constant(.string("name")))
        let code = finish(assembler, registerCount: 2)
        #expect(
            code.disassembly == """
                0: loadConstant r1, 0
                3: jumpIfNotLess r1, r0, -> 18
                7: addNumber r1, r1, 2.5
                11: jumpIfNotLess r1, r0, -> 18
                15: loop -> 7, 3 steps
                18: strictlyEqual r1, this, function
                22: throwUninitialized "name"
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
        // A target on both sides, for the instructions that jump.
        let load = [Int32(JSOpcode.loadNull.rawValue), 0]
        let length = Int32(opcode.format.length)
        let operands = opcode.format.operands.map { kind -> Int32 in
            switch kind {
            case .source, .destination, .update: JSBytecode.operand(ofRegister: 0)
            case .constant, .number: 0
            case .jump: length
            case .backJump: -2
            case .cost: 1
            }
        }
        let code = code(
            load + [Int32(opcode.rawValue)] + operands + [Int32(JSOpcode.return.rawValue), 0],
            [.number(1)],
            registerCount: 1
        )
        #expect(code.defect == nil)
        let instruction = try #require(code.instruction(at: 2))
        #expect(instruction.opcode == opcode)
        #expect(code.disassembly.split(separator: "\n").count == 3)
    }

    struct Defect: @unchecked Sendable, CustomTestStringConvertible {
        let words: [Int32]
        var constants: [JSValue] = []
        let message: String

        var testDescription: String { message }
    }

    private static func word(_ opcode: JSOpcode) -> Int32 { Int32(opcode.rawValue) }
    private static let register = JSBytecode.operand(ofRegister: 1)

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
                words: [word(.jump), 3, word(.return), 0],
                message: "word 0: the target 3 is not an instruction"
            ),
            Defect(
                words: [word(.jump), 4, word(.return), 0],
                message: "word 0: the target 4 is not an instruction"
            ),
        ]
    )
    func defects(_ defect: Defect) {
        let code = code(defect.words, defect.constants, registerCount: 2)
        #expect(code.defect == defect.message)
    }
}
