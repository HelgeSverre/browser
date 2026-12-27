enum JSTokenKind: UInt8 {
    case eof
    case identifier
    /// `#name`. The name leaves out the `#`.
    case privateName
    case number, bigInt, string
    /// A template up to its first substitution or its end. The parser knows whether a tag permits
    /// invalid escapes.
    case template

    // Punctuators
    case leftBrace, rightBrace, leftParenthesis, rightParenthesis, leftBracket, rightBracket
    case semicolon, comma, colon, dot, ellipsis, question, optionalChain, arrow
    case increment, decrement, not, tilde
    case plus, minus, star, slash, percent, starStar, ampersand, bar, caret
    case leftShift, rightShift, unsignedRightShift
    case less, greater, lessEqual, greaterEqual, equal, notEqual, strictEqual, strictNotEqual
    case and, or, nullish
    case assign, plusAssign, minusAssign, starAssign, slashAssign, percentAssign, starStarAssign
    case ampersandAssign, barAssign, caretAssign
    case leftShiftAssign, rightShiftAssign, unsignedRightShiftAssign
    case andAssign, orAssign, nullishAssign

    // Keywords, in the order of their names in every table of names.
    case `break`, `case`, `catch`, `class`, const, `continue`, debugger, `default`, delete, `do`
    case `else`, `enum`, export, extends, `false`, finally, `for`, function, `if`, `import`, `in`
    case instanceof, new, null, `return`, `super`, `switch`, this, `throw`, `true`, `try`, typeof
    case `var`, void, `while`, with

    static let keywordCount: UInt32 = 36
    static let keywords = (0..<keywordCount).map { keyword(JSName(number: $0)) }

    /// The kind of a token that spells a keyword.
    @inline(__always)
    static func keyword(_ name: JSName) -> JSTokenKind {
        JSTokenKind(rawValue: JSTokenKind.break.rawValue + UInt8(truncatingIfNeeded: name.number)) ?? .eof
    }

    var isKeyword: Bool { rawValue >= JSTokenKind.break.rawValue }

    /// Whether an expression cannot go on with the token.
    var endsExpression: Bool {
        switch self {
        case .comma, .rightParenthesis, .rightBracket, .rightBrace, .semicolon, .colon: true
        default: false
        }
    }

    /// The text of a punctuator or keyword.
    var spelling: String {
        switch self {
        case .eof, .identifier, .privateName, .number, .bigInt, .string, .template: ""
        case .leftBrace: "{"
        case .rightBrace: "}"
        case .leftParenthesis: "("
        case .rightParenthesis: ")"
        case .leftBracket: "["
        case .rightBracket: "]"
        case .semicolon: ";"
        case .comma: ","
        case .colon: ":"
        case .dot: "."
        case .ellipsis: "..."
        case .question: "?"
        case .optionalChain: "?."
        case .arrow: "=>"
        case .increment: "++"
        case .decrement: "--"
        case .not: "!"
        case .tilde: "~"
        default:
            binaryOperator?.operation.rawValue ?? assignmentOperator?.rawValue ?? String(describing: self)
        }
    }

    var unaryOperator: JSUnaryOperator? {
        switch self {
        case .delete: .delete
        case .void: .void
        case .typeof: .typeof
        case .plus: .plus
        case .minus: .minus
        case .tilde: .bitwiseNot
        case .not: .logicalNot
        default: nil
        }
    }

    /// The operator between two operands. One with a higher precedence binds them more tightly.
    var binaryOperator: (operation: JSBinaryOperator, precedence: Int)? {
        switch self {
        case .nullish: (.nullishCoalescing, 1)
        case .or: (.logicalOr, 2)
        case .and: (.logicalAnd, 3)
        case .bar: (.bitwiseOr, 4)
        case .caret: (.bitwiseXor, 5)
        case .ampersand: (.bitwiseAnd, 6)
        case .equal: (.looselyEqual, 7)
        case .notEqual: (.looselyNotEqual, 7)
        case .strictEqual: (.strictlyEqual, 7)
        case .strictNotEqual: (.strictlyNotEqual, 7)
        case .less: (.lessThan, 8)
        case .lessEqual: (.lessThanOrEqual, 8)
        case .greater: (.greaterThan, 8)
        case .greaterEqual: (.greaterThanOrEqual, 8)
        case .instanceof: (.instanceOf, 8)
        case .in: (.inOperator, 8)
        case .leftShift: (.leftShift, 9)
        case .rightShift: (.rightShift, 9)
        case .unsignedRightShift: (.unsignedRightShift, 9)
        case .plus: (.add, 10)
        case .minus: (.subtract, 10)
        case .star: (.multiply, 11)
        case .slash: (.divide, 11)
        case .percent: (.remainder, 11)
        case .starStar: (.power, 12)
        default: nil
        }
    }

    var assignmentOperator: JSAssignmentOperator? {
        switch self {
        case .assign: .assign
        case .plusAssign: .addAssign
        case .minusAssign: .subtractAssign
        case .starAssign: .multiplyAssign
        case .slashAssign: .divideAssign
        case .percentAssign: .remainderAssign
        case .starStarAssign: .powerAssign
        case .ampersandAssign: .bitwiseAndAssign
        case .barAssign: .bitwiseOrAssign
        case .caretAssign: .bitwiseXorAssign
        case .leftShiftAssign: .leftShiftAssign
        case .rightShiftAssign: .rightShiftAssign
        case .unsignedRightShiftAssign: .unsignedRightShiftAssign
        case .andAssign: .logicalAndAssign
        case .orAssign: .logicalOrAssign
        case .nullishAssign: .nullishCoalescingAssign
        default: nil
        }
    }
}

struct JSToken {
    struct Flags: OptionSet {
        let rawValue: UInt8
        /// A line terminator separates this token from the previous one.
        static let newlineBefore = Flags(rawValue: 1)
        /// The literal uses legacy octal syntax, which strict mode code rejects.
        static let legacyOctal = Flags(rawValue: 2)
        /// The identifier or string literal was spelled using an escape sequence.
        static let escaped = Flags(rawValue: 4)
        /// The template ends with this part.
        static let endsTemplate = Flags(rawValue: 8)
        /// The lexer could not read the token, which looks like the end of the source.
        static let failed = Flags(rawValue: 16)
    }

    var kind = JSTokenKind.eof
    var flags: Flags = []
    /// The name of an identifier, a keyword or a private name.
    var name = JSName(number: 0)
    /// The bytes of the source that the token takes, without the trivia before it.
    var range = 0..<0
    /// The value of a number.
    var number = 0.0
    /// Where the lexer keeps the value of a string with escapes or of a BigInt.
    var valueIndex = 0

    var newlineBefore: Bool { flags.contains(.newlineBefore) }
    var legacyOctal: Bool { flags.contains(.legacyOctal) }
    var escaped: Bool { flags.contains(.escaped) }

    /// Whether this is the identifier `name` in plain letters.
    @inline(__always)
    func isWord(_ name: JSKnownName) -> Bool { kind == .identifier && self.name == name && !escaped }
}
