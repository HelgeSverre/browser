import Platform
import Synchronization

enum JSVariableKind {
    case `var`
    case `let`
    case const
    case using
    case awaitUsing

    var isResource: Bool { self == .using || self == .awaitUsing }
    var isConstant: Bool { self == .const || isResource }
}

/// A stable identity for the lexical layout created at one source position.
final class JSLayoutToken {
    private var names = JSRepeatedNames()

    /// Runs `body`, which declares the names of this layout in an empty scope.
    func declareNames(in scope: JSScope, _ body: () -> Void) {
        names.begin(scope)
        body()
        names.finish(scope)
    }
}

/// The names that every scope of one origin declares. The first scope collects them, and the others
/// start with the same list.
struct JSRepeatedNames {
    private var names: JSBindingNames?

    /// Declares the names in an empty scope as variables without a value.
    func begin(_ scope: JSScope) { if let names { scope.bindings.declare(names) } }

    /// Remembers the names that a scope has got since `begin`.
    mutating func finish(_ scope: JSScope) { if names == nil { names = scope.bindings.names } }
}

struct JSLexicalName {
    let name: String
    let isConstant: Bool
    let layout: JSLayoutToken

    init(name: String, isConstant: Bool, layout: JSLayoutToken = JSLayoutToken()) {
        self.name = name
        self.isConstant = isConstant
        self.layout = layout
    }
}

/// The declarations a scope instantiates before its statements run.
struct JSDeclarations {
    var lexicals: [JSLexicalName] = []
    var functions: [JSFunctionNode] = []
    /// Shared by copies of this declaration set so all executions of one block share a layout identity.
    let layout = JSLayoutToken()

    init() {}
    init(lexicals: [JSLexicalName] = [], functions: [JSFunctionNode] = []) {
        self.lexicals = lexicals
        self.functions = functions
    }

    var isEmpty: Bool { lexicals.isEmpty && functions.isEmpty }
}

/// Why the syntax-tree evaluator runs a function.
enum JSEvaluatorReason {
    /// Direct `eval` in the function or in one inside it can reach every name.
    case directEval
    case with
}

/// What sets the code of a script, of a module or of the source for `eval` apart from that of a function.
struct JSProgramCode {
    /// Whether the caller gets the value of the last statement that has one.
    let keepsValue: Bool
    /// The names of the code that a record from outside of it holds.
    var lexicals: [JSLexicalName] = []
    /// The functions that become properties of the global object when the code starts.
    var functions: [JSFunctionNode] = []
}

final class JSFunctionNode {
    /// The functions of a script share its text.
    /// Dynamic functions parse the two wrapped strings independently.
    enum Source {
        case script(JSSourceText, Range<Int>)
        case dynamic(head: String, block: String)
    }

    var source: Source?

    var sourceText: String? {
        switch source {
        case .script(let source, let range): return source.text(in: range)
        case .dynamic(let head, let block):
            let prefix = isAsync ? "async function" : "function"
            return "\(prefix)\(isGenerator ? "*" : "") \(name ?? "anonymous")\(head)\(block)"
        case nil: return nil
        }
    }

    enum Kind {
        case normal
        case baseConstructor
        case derivedConstructor
    }

    var kind = Kind.normal
    /// Nil for a function.
    var program: JSProgramCode?
    /// The constructor of a class that declares none.
    var isDefaultConstructor = false
    var name: String? { didSet { cachedNameString = nil } }
    /// Only a default export may declare an anonymous function.
    var declarationName: String { name ?? "*default*" }
    /// A name taken from the binding or property that an anonymous function is assigned to.
    var inferredName: String? { didSet { cachedNameString = nil } }
    /// The name of a class method whose key is not computed, or what the constructor of a class without a
    /// name takes from the place of the class. Traces do not mention it.
    var memberName: String? { didSet { cachedNameString = nil } }
    /// Cached `JSString` for the lazy `name` property of functions created from this node.
    private var cachedNameString: JSString?

    @inline(__always)
    var nameString: JSString {
        if let cached = cachedNameString { return cached }
        let value = JSString(name ?? inferredName ?? memberName ?? "")
        cachedNameString = value
        return value
    }
    /// A class field initializer or static block, where a direct `eval` may not mention `arguments`.
    var forbidsArguments = false
    /// The names bound by the parameter list, in source order.
    var parameters: [String] = []
    /// Packed identifiers matching `parameters` and `varNames`.
    var parameterIdentifiers: [JSIdentifier] = []
    var varIdentifiers: [JSIdentifier] = []
    /// The parameter that each element of a non-strict arguments object stands for. A repeated name
    /// belongs to its last parameter only.
    private(set) lazy var mirroredParameters: [JSIdentifier?] = {
        var seen: Set<JSString> = []
        let names = parameters.reversed().map { name in
            seen.insert(JSString(name)).inserted ? JSIdentifier(name) : nil
        }
        return names.reversed()
    }()
    /// The parameter list when it has a default value, a pattern or a rest parameter.
    var formals: [JSParameter]?
    /// The value of the `length` property: the parameters before the first default or rest.
    var length = 0
    var body: [JSStatement] = []
    var strict = false
    var isArrow = false
    var isAsync = false
    var isGenerator = false
    /// The script or module that supplied this function's source text.
    var dynamicImportReferrer: JSDynamicImportReferrer?
    /// A named function expression binds its own name in a scope around its closure.
    var bindsOwnName = false { didSet { checksOwnName = bindsOwnName } }
    /// Whether it is still open that code of the function can use the bound name.
    private var checksOwnName = false
    /// Methods and accessors cannot be constructed and own no `prototype` property.
    var isMethod = false
    /// The body, or an arrow function inside it, refers to `arguments` or calls `eval`.
    var usesArguments = false
    /// The body, or an arrow function inside it, reads `this`.
    var usesThis = false
    /// The body, or an arrow function inside it, observes the function object
    /// (`new.target`, `super` or direct `eval`).
    var usesFunctionObject = false
    /// Whether code in this function can look up a `super` property. The home object of any other
    /// method would only form a cycle between the method and the object that has it.
    var needsHomeObject: Bool { isMethod && usesFunctionObject }
    /// The body contains a dynamic `import()` expression.
    /// Annex B.3.3: a sloppy block-level declaration that also assigns the `var` of its function.
    var hoistsToVarScope = false
    var varNames: [String] = []
    var declarations = JSDeclarations()
    /// One scope whose bindings layout matches this function and whose call has
    /// completed without escaping. Reusing it avoids rebuilding the table.
    var reusableScope: JSScope?
    /// The names of the scope of a call that the syntax-tree evaluator runs.
    var scopeNames = JSRepeatedNames()
    /// How the names of this function relate to the code around and inside it, once analyzed. Of a
    /// function without a tree only the names that it uses from outside are known.
    var names: JSFunctionNames? {
        get { analyzedNames ?? unparsed?.names }
        set { analyzedNames = newValue }
    }
    private var analyzedNames: JSFunctionNames?
    /// Where to find the function in the source while it has no tree. Its parameters, variables,
    /// declarations and body are empty until the first call parses them.
    var unparsed: JSUnparsedFunction?
    /// The bytecode of the function, once a call has compiled it.
    var compiled: JSBytecode? {
        didSet { compiledRaw = compiled.map { Unmanaged.passUnretained($0).toOpaque() } }
    }
    /// Raw, non-owning pointer mirroring `compiled` so calls do not retain/release.
    private(set) var compiledRaw: UnsafeMutableRawPointer?
    /// Why the syntax-tree evaluator has to run this function, once a call has found that out.
    var evaluatorReason: JSEvaluatorReason?
    /// True once compiling this function exhausted the native stack even on a large worker thread.
    var compileFailed = false
    /// The slots that the last object of this constructor used, to make room for the next one at once.
    private(set) var instanceSlots: UInt8 = 0
    /// Cached call-shape flags computed when parsing finishes.
    var isDirectCallable = false
    var isReceiverIndependent = false

    var returnsObjectWithoutReceiver: Bool {
        // Location metadata is transparent to the constructor analysis.
        // Execution still goes through the original statement and source frame.
        guard isReceiverIndependent, var first = body.first else { return false }
        if case .located(_, let statement) = first { first = statement }
        guard case .return(let expression?) = first else { return false }
        switch expression {
        case .object, .array, .function, .class, .regExp, .new: return true
        default: return false
        }
    }
    /// A direct `eval` reference in the body can add bindings to this function's variable scope.
    var usesDirectEval = false
    private var parameterScopeLayoutStorage: JSLayoutToken?
    private var bodyScopeLayoutStorage: JSLayoutToken?
    private var ownNameScopeLayoutStorage: JSLayoutToken?

    func parameterScopeLayout() -> JSLayoutToken {
        if let token = parameterScopeLayoutStorage { return token }
        let token = JSLayoutToken()
        parameterScopeLayoutStorage = token
        return token
    }

    func bodyScopeLayout() -> JSLayoutToken {
        if let token = bodyScopeLayoutStorage { return token }
        let token = JSLayoutToken()
        bodyScopeLayoutStorage = token
        return token
    }

    /// Decides for the first function of this node whether its code can reach its own name. Every
    /// function of the node needs the same scopes around it, because its code remembers how far away
    /// a name is.
    func dropUnusedOwnName(stackLimit: NativeStackLimit) {
        guard checksOwnName, let name else { return }
        checksOwnName = false
        guard let names = JSFunctionNames.names(of: self, stackLimit: stackLimit) else { return }
        if !names.isOpen, !names.containsFree(name) { bindsOwnName = false }
    }

    func ownNameScopeLayout() -> JSLayoutToken {
        if let token = ownNameScopeLayoutStorage { return token }
        let token = JSLayoutToken()
        ownNameScopeLayoutStorage = token
        return token
    }

    var isOrdinaryConstructor: Bool { !isArrow && !isMethod && !isGenerator && !isAsync }
    /// Whether its functions start with a property `prototype`.
    var hasPrototypeProperty: Bool { isOrdinaryConstructor || isGenerator }

    /// Learns from an object that `new` returns for this constructor, and takes back room that it did
    /// not need. An object that is used like a map says nothing about the next.
    func noteInstance(_ object: JSObject) {
        object.trimSlots()
        guard !object.shape.isDictionary else { return }
        let count = UInt8(clamping: object.shape.slotCount)
        if count != instanceSlots { instanceSlots = count }
    }
}

struct JSClassMember {
    enum Kind {
        case method
        case getter
        case setter
        case field
        case staticBlock
    }

    /// Unused when `privateName` is set and for a static block.
    let key: JSPropertyNode.Key
    let privateName: JSIdentifier?
    let kind: Kind
    let isStatic: Bool
    /// The method, accessor or static block body, or the initializer of a field. Nil for a bare field.
    let function: JSFunctionNode?

    /// The value that a field has at the start of every object, if its initializer is a literal.
    var fieldConstant: JSValue? {
        guard kind == .field else { return nil }
        guard let function else { return .undefined }
        guard case .return(.literal(let value)?)? = function.body.first else { return nil }
        return value
    }
}

final class JSClassNode {
    let layout = JSLayoutToken()
    var name: String?
    var inferredName: String? { didSet { constructor.memberName = inferredName } }
    var heritage: JSExpression?
    let constructor: JSFunctionNode
    var members: [JSClassMember] = []
    /// The private names the class body declares.
    var privateNames: [String] = []
    /// Whether the name of the class is in a record although nothing says that a member uses it.
    var keepsNameInRecord = false

    /// The record around the members, which has the private names and the name of the class.
    private(set) lazy var environment = JSBlockEnvironment(
        names: JSEnvironmentLayout(
            lexicals: name.map { [JSLexicalName(name: $0, isConstant: true)] } ?? [],
            privateNames: privateNames
        ),
        layout: layout
    )

    init(constructor: JSFunctionNode) { self.constructor = constructor }
}

/// The strings of one tagged template in the source. Every evaluation passes the same array to the tag.
final class JSTemplateSite {
    /// nil where the segment has an invalid escape sequence.
    let cooked: [JSString?]
    let raw: [String]
    var object: JSObject?

    init(cooked: [JSString?], raw: [String]) {
        self.cooked = cooked
        self.raw = raw
    }
}

final class JSProgramNode {
    var hasTopLevelAwait = false
    /// The code outside of functions, or an arrow function there, calls `eval` directly.
    var usesDirectEval = false
    var body: [JSStatement] = []
    var sourceName: String?
    var dynamicImportReferrer: JSDynamicImportReferrer?
    var strict = false
    var varNames: [String] = []
    var declarations = JSDeclarations()
    var moduleImports: [JSImportEntry] = []
    var moduleExports: [JSExportEntry] = []
    var moduleRequests: [JSModuleRequest] = []

    /// The statements as those of an arrow function, which has the `this` of the record around it. Other
    /// code declares the names of a script and of a module in that record.
    func function(_ code: JSProgramCode) -> JSFunctionNode {
        let node = JSFunctionNode()
        node.program = code
        node.body = body
        node.strict = strict
        node.isArrow = true
        node.isAsync = hasTopLevelAwait
        node.usesDirectEval = usesDirectEval
        node.dynamicImportReferrer = dynamicImportReferrer
        return node
    }
}

final class JSBlockNode {
    var statements: [JSStatement]
    var declarations: JSDeclarations
    private var catchLayoutStorage: JSLayoutToken?

    init(statements: [JSStatement], declarations: JSDeclarations = JSDeclarations()) {
        self.statements = statements
        self.declarations = declarations
    }

    /// Layout identity of the catch-parameter environment wrapped around this handler block.
    func catchLayout() -> JSLayoutToken {
        if let token = catchLayoutStorage { return token }
        let token = JSLayoutToken()
        catchLayoutStorage = token
        return token
    }
}

struct JSPropertyNode {
    enum Key {
        case fixed(JSString)
        case computed(JSExpression)
    }

    enum Kind {
        case value
        case getter
        case setter
        case prototype
        /// `...value`. The key is unused.
        case spread
    }

    let key: Key
    let kind: Kind
    let value: JSExpression
}

struct JSSwitchCase {
    /// `nil` marks the `default` clause.
    let test: JSExpression?
    let body: [JSStatement]
}

enum JSSwitchMatch {
    /// Case tests are not all numeric literals and must be evaluated in order.
    case fallback
    /// The starting clause, or nil when no clause matches and no default exists.
    case start(Int?)
}

/// Constant numeric switch labels can be matched without evaluating every
/// earlier test on each dispatch. Obfuscated state machines dispatch through
/// large switches on every instruction.
final class JSSwitchCache {
    private var built = false
    private var numeric: [UInt64: Int]?
    private var defaultIndex: Int?

    private func build(_ cases: [JSSwitchCase]) {
        built = true
        var map: [UInt64: Int] = [:]
        var fallback: Int?
        for (index, clause) in cases.enumerated() {
            guard let test = clause.test else {
                fallback = index
                continue
            }
            guard case .literal(.number(let number)) = test, !number.isNaN else {
                numeric = nil
                return
            }
            let normalized = number == 0 ? 0.0 : number
            let key = normalized.bitPattern
            if map[key] == nil { map[key] = index }
        }
        numeric = map
        defaultIndex = fallback
    }

    func match(cases: [JSSwitchCase], subject: JSValue) -> JSSwitchMatch {
        if !built { build(cases) }
        guard let numeric else { return .fallback }
        guard case .number(let number) = subject, !number.isNaN else {
            return .start(defaultIndex)
        }
        let normalized = number == 0 ? 0.0 : number
        return .start(numeric[normalized.bitPattern] ?? defaultIndex)
    }
}

struct JSVariableDeclarator {
    /// The bound name. Empty when `pattern` is set.
    let name: String
    /// Cached packed key for the bound name when it is short ASCII.
    let packed: PackedASCII?
    let pattern: JSPattern?
    let initializer: JSExpression?
}

/// An identifier occurrence in parsed code with its packed lookup key cached.
final class JSIdentifier {
    let name: String
    let packed: PackedASCII?
    /// Precomputed raw UTF-16 key used when `packed` is nil (non-ASCII or >16 bytes),
    /// preserving ECMAScript code-unit identity without Unicode normalization.
    let longKey: JSString?
    /// Last declarative var-scope binding resolved for this name. The scope
    /// pointer and slot key are validated before reuse.
    var cachedScopeRaw: UnsafeMutableRawPointer?
    var cachedSlot = -1
    /// Static binding resolution keyed by the starting scope's layout identity.
    /// A slot of -1 means the identifier resolves on an object environment.
    var staticLayout: UnsafeMutableRawPointer?
    var staticTargetLayout: UnsafeMutableRawPointer?
    var staticDelta: Int32 = 0
    var staticSlot: Int32 = -1
    var staticEpoch: UInt64 = 0
    /// Where the object of that environment has the property.
    var objectPlace = JSRememberedSlot()

    convenience init(_ name: String) { self.init(name, packed: name.packedASCII) }

    init(_ name: String, packed: PackedASCII?) {
        self.name = name
        self.packed = packed
        self.longKey = packed == nil ? JSString(name) : nil
    }
}

extension JSIdentifier {
    /// Starts the name of every binding that holds a private name. No identifier of a script has it.
    static let privatePrefix = "#"

    /// Numbers for the private names that are too long for a slot of their own.
    private static let longPrivateNames = Mutex<[JSString: Int]>([:])

    /// The identifier under which the record of a class body holds the private name `#privateName`. It is
    /// always short, so that every private name has a slot.
    convenience init(privateName: String) {
        let name = Self.privatePrefix + privateName
        guard name.packedASCII == nil else {
            self.init(name)
            return
        }
        let number = Self.longPrivateNames.withLock { numbers in
            let number = numbers[JSString(privateName)] ?? numbers.count
            numbers[JSString(privateName)] = number
            return number
        }
        self.init("\(Self.privatePrefix):\(number)")
    }
}

/// A binding pattern or a destructuring assignment target.
indirect enum JSPattern {
    /// An identifier in a binding pattern, or any simple assignment target.
    case target(JSExpression)
    case object([JSPatternProperty], rest: JSPattern?)
    /// `nil` elements are elisions.
    case array([JSPatternElement?], rest: JSPattern?)

    var isIdentifier: Bool {
        if case .target(.identifier) = self { return true }
        return false
    }

    /// The identifiers a binding pattern declares, in source order.
    var boundNames: [String] {
        switch self {
        case .target(.identifier(let identifier)): return [identifier.name]
        case .target: return []
        case .object(let properties, let rest):
            return properties.flatMap(\.element.pattern.boundNames) + (rest?.boundNames ?? [])
        case .array(let elements, let rest):
            return elements.flatMap { $0?.pattern.boundNames ?? [] } + (rest?.boundNames ?? [])
        }
    }
}

struct JSPatternElement {
    let pattern: JSPattern
    let initializer: JSExpression?
}

struct JSPatternProperty {
    let key: JSPropertyNode.Key
    let element: JSPatternElement
}

struct JSParameter {
    let element: JSPatternElement
    let isRest: Bool
}

enum JSUnaryOperator: String, Sendable {
    case delete, void, typeof
    case plus = "+"
    case minus = "-"
    case bitwiseNot = "~"
    case logicalNot = "!"
}

enum JSBinaryOperator: String, Sendable {
    case add = "+"
    case subtract = "-"
    case multiply = "*"
    case divide = "/"
    case remainder = "%"
    case power = "**"
    case bitwiseAnd = "&"
    case bitwiseOr = "|"
    case bitwiseXor = "^"
    case leftShift = "<<"
    case rightShift = ">>"
    case unsignedRightShift = ">>>"
    case lessThan = "<"
    case greaterThan = ">"
    case lessThanOrEqual = "<="
    case greaterThanOrEqual = ">="
    case looselyEqual = "=="
    case looselyNotEqual = "!="
    case strictlyEqual = "==="
    case strictlyNotEqual = "!=="
    case instanceOf = "instanceof"
    case inOperator = "in"
    case logicalAnd = "&&"
    case logicalOr = "||"
    case nullishCoalescing = "??"
}

enum JSAssignmentOperator: String, Sendable {
    case assign = "="
    case addAssign = "+="
    case subtractAssign = "-="
    case multiplyAssign = "*="
    case divideAssign = "/="
    case remainderAssign = "%="
    case powerAssign = "**="
    case bitwiseAndAssign = "&="
    case bitwiseOrAssign = "|="
    case bitwiseXorAssign = "^="
    case leftShiftAssign = "<<="
    case rightShiftAssign = ">>="
    case unsignedRightShiftAssign = ">>>="
    case logicalAndAssign = "&&="
    case logicalOrAssign = "||="
    case nullishCoalescingAssign = "??="

    /// The arithmetic or bitwise operation a compound assignment applies.
    var binary: JSBinaryOperator? {
        switch self {
        case .assign: return nil
        case .addAssign: return .add
        case .subtractAssign: return .subtract
        case .multiplyAssign: return .multiply
        case .divideAssign: return .divide
        case .remainderAssign: return .remainder
        case .powerAssign: return .power
        case .bitwiseAndAssign: return .bitwiseAnd
        case .bitwiseOrAssign: return .bitwiseOr
        case .bitwiseXorAssign: return .bitwiseXor
        case .leftShiftAssign: return .leftShift
        case .rightShiftAssign: return .rightShift
        case .unsignedRightShiftAssign: return .unsignedRightShift
        case .logicalAndAssign, .logicalOrAssign, .nullishCoalescingAssign: return nil
        }
    }

    var isLogical: Bool {
        switch self {
        case .logicalAndAssign, .logicalOrAssign, .nullishCoalescingAssign: return true
        default: return false
        }
    }
}

/// Call sites can share an immutable argument array across executions when
/// every operand is a primitive literal. Object, function and RegExp literals
/// still create fresh values. Keep the syntax for async and nested list frames.
struct JSCallArguments {
    let expressions: [JSExpression]
    let literals: [JSValue]?
    let needsListFrame: Bool
    let canPassDirectly: Bool

    init(_ expressions: [JSExpression]) {
        self.expressions = expressions
        needsListFrame = !expressions.allSatisfy(\.isLeafArgument)
        canPassDirectly = expressions.count <= 4 && !expressions.contains(where: \.isSpread)
        var values: [JSValue] = []
        for expression in expressions {
            guard case .literal(let value) = expression else {
                literals = nil
                return
            }
            values.append(value)
        }
        literals = values
    }
}

indirect enum JSExpression {
    case literal(JSValue)
    case identifier(JSIdentifier)
    case this
    /// `nil` elements are holes.
    case array([JSExpression?])
    case object([JSPropertyNode])
    case template([JSString], [JSExpression])
    case taggedTemplate(JSExpression, JSTemplateSite, [JSExpression])
    case conditional(JSExpression, JSExpression, JSExpression)
    case function(JSFunctionNode)
    case unary(JSUnaryOperator, JSExpression)
    case `await`(JSExpression)
    case `yield`(JSExpression?)
    case yieldStar(JSExpression)
    case importMeta
    /// `import(specifier[, options])`.
    case dynamicImport(JSExpression, JSExpression?)
    case binary(JSExpression, JSBinaryOperator, JSExpression)
    case sequence([JSExpression])
    case assignment(JSExpression, JSAssignmentOperator, JSExpression)
    case member(JSExpression, JSExpression, packed: PackedASCII? = nil)
    case call(JSExpression, JSCallArguments, JSSourcePosition?)
    case new(JSExpression, [JSExpression])
    case optionalMember(JSExpression, JSExpression)
    case optionalCall(JSExpression, [JSExpression], JSSourcePosition?)
    /// The extent of an optional chain. A short-circuit inside it produces `undefined` here.
    case optionalChain(JSExpression)
    case update(JSExpression, delta: Double, prefix: Bool)
    /// `...value` in an array literal or an argument list.
    case spread(JSExpression)
    case `class`(JSClassNode)
    /// `super[key]`.
    case superMember(JSExpression)
    /// `super(...)`.
    case superCall([JSExpression])
    case newTarget
    /// A regular expression literal: its pattern and the program compiled from it.
    case regExp(JSRegExpState)
    /// `object.#name`.
    case privateMember(JSExpression, JSIdentifier)
    case optionalPrivateMember(JSExpression, JSIdentifier)
    /// `#name in object`.
    case privateIn(JSIdentifier, JSExpression)
    /// A destructuring assignment.
    case destructure(JSPattern, JSExpression)
}

enum JSIterationKind {
    case `in`, of, awaitOf
}

indirect enum JSStatement {
    case located(JSSourcePosition, JSStatement)
    case expression(JSExpression)
    case block(JSBlockNode)
    case variable(JSVariableKind, [JSVariableDeclarator])
    /// Function declarations are instantiated when their scope is entered.
    case function(JSFunctionNode)
    /// A class declaration initializes its lexical binding when it is executed.
    case classDeclaration(JSClassNode)
    /// The synthetic binding used by an expression-form default export.
    case moduleDefault(JSExpression)
    case `return`(JSExpression?)
    case `if`(JSExpression, JSStatement, JSStatement?)
    case `while`(JSExpression, JSStatement)
    case doWhile(JSStatement, JSExpression)
    case `for`(
        initializer: JSStatement?,
        test: JSExpression?,
        update: JSExpression?,
        body: JSStatement,
        perIteration: [JSLexicalName],
        capturesPerIteration: Bool
    )
    case forIn(
        kind: JSVariableKind?,
        target: JSPattern,
        object: JSExpression,
        body: JSStatement,
        iteration: JSIterationKind,
        layout: JSLayoutToken
    )
    case `break`(JSString?)
    case `continue`(JSString?)
    case `throw`(JSExpression)
    case `try`(JSBlockNode, parameter: JSPattern?, handler: JSBlockNode?, finalizer: JSBlockNode?)
    case `switch`(JSExpression, [JSSwitchCase], JSDeclarations, JSSwitchCache)
    case labeled(JSString, JSStatement)
    case with(JSExpression, JSStatement)
    case debugger
    case empty

    var isResourceDeclaration: Bool {
        switch self {
        case .located(_, let body): body.isResourceDeclaration
        case .variable(let kind, _): kind.isResource
        default: false
        }
    }

    /// Whether evaluating the statement can create a function or evaluate
    /// code that observes the current lexical environment. A loop head with
    /// lexical declarations only needs a fresh binding per iteration when
    /// one of its parts can capture it.
    var createsClosure: Bool {
        switch self {
        case .located(_, let body): return body.createsClosure
        case .expression(let expression): return expression.createsClosure
        case .block(let block):
            return block.declarations.createsClosure || block.statements.contains(where: \.createsClosure)
        case .variable(_, let declarators):
            return declarators.contains {
                $0.initializer?.createsClosure == true || $0.pattern?.createsClosure == true
            }
        case .function, .classDeclaration: return true
        case .moduleDefault(let expression), .throw(let expression): return expression.createsClosure
        case .return(let expression): return expression?.createsClosure == true
        case .if(let test, let yes, let no):
            return test.createsClosure || yes.createsClosure || no?.createsClosure == true
        case .while(let test, let body), .doWhile(let body, let test):
            return test.createsClosure || body.createsClosure
        case .for(let initializer, let test, let update, let body, _, _):
            return initializer?.createsClosure == true || test?.createsClosure == true
                || update?.createsClosure == true || body.createsClosure
        case .forIn(_, let target, let object, let body, _, _):
            return target.createsClosure || object.createsClosure || body.createsClosure
        case .try(let block, let parameter, let handler, let finalizer):
            return block.createsClosure || parameter?.createsClosure == true
                || handler?.createsClosure == true
                || finalizer?.createsClosure == true
        case .switch(let expression, let cases, let declarations, _):
            return expression.createsClosure || declarations.createsClosure
                || cases.contains {
                    $0.test?.createsClosure == true || $0.body.contains(where: \.createsClosure)
                }
        case .labeled(_, let body): return body.createsClosure
        case .with(let object, let body): return object.createsClosure || body.createsClosure
        case .break, .continue, .debugger, .empty: return false
        }
    }
}

extension JSBlockNode {
    var createsClosure: Bool {
        declarations.createsClosure || statements.contains(where: \.createsClosure)
    }
}

extension JSDeclarations {
    var createsClosure: Bool { !functions.isEmpty }
}

extension JSPattern {
    var createsClosure: Bool {
        switch self {
        case .target(let expression): return expression.createsClosure
        case .object(let properties, let rest):
            return properties.contains {
                $0.key.createsClosure || $0.element.createsClosure
            } || rest?.createsClosure == true
        case .array(let elements, let rest):
            return elements.contains { $0?.createsClosure == true } || rest?.createsClosure == true
        }
    }
}

extension JSPatternElement {
    var createsClosure: Bool { pattern.createsClosure || initializer?.createsClosure == true }
}

extension JSPropertyNode.Key {
    var createsClosure: Bool {
        if case .computed(let expression) = self { return expression.createsClosure }
        return false
    }
}

extension JSPropertyNode {
    var createsClosure: Bool { key.createsClosure || value.createsClosure }
}

extension JSExpression {
    var isSpread: Bool {
        if case .spread = self { return true }
        return false
    }

    var isLiteralString: Bool {
        if case .literal(.string) = self { return true }
        return false
    }

    var createsClosure: Bool {
        switch self {
        case .literal, .this, .importMeta, .newTarget, .regExp: return false
        case .identifier(let identifier): return identifier.name == "eval"
        case .array(let elements): return elements.contains { $0?.createsClosure == true }
        case .object(let properties): return properties.contains(where: \.createsClosure)
        case .template(_, let expressions): return expressions.contains(where: \.createsClosure)
        case .taggedTemplate(let tag, _, let expressions):
            return tag.createsClosure || expressions.contains(where: \.createsClosure)
        case .conditional(let condition, let yes, let no):
            return condition.createsClosure || yes.createsClosure || no.createsClosure
        case .function, .class: return true
        case .unary(_, let operand), .await(let operand), .yieldStar(let operand),
            .spread(let operand), .optionalChain(let operand), .superMember(let operand),
            .privateMember(let operand, _), .optionalPrivateMember(let operand, _):
            return operand.createsClosure
        case .yield(let operand): return operand?.createsClosure == true
        case .dynamicImport(let specifier, let options):
            return specifier.createsClosure || options?.createsClosure == true
        case .binary(let left, _, let right):
            return left.createsClosure || right.createsClosure
        case .sequence(let expressions): return expressions.contains(where: \.createsClosure)
        case .assignment(let target, _, let value):
            return target.createsClosure || value.createsClosure
        case .member(let object, let key, _), .optionalMember(let object, let key):
            return object.createsClosure || key.createsClosure
        case .call(let callee, let arguments, _):
            return callee.createsClosure || arguments.expressions.contains(where: \.createsClosure)
        case .optionalCall(let callee, let arguments, _):
            return callee.createsClosure || arguments.contains(where: \.createsClosure)
        case .new(let callee, let arguments):
            return callee.createsClosure || arguments.contains(where: \.createsClosure)
        case .update(let target, _, _): return target.createsClosure
        case .superCall(let arguments): return arguments.contains(where: \.createsClosure)
        case .privateIn(_, let object): return object.createsClosure
        case .destructure(let pattern, let source):
            return pattern.createsClosure || source.createsClosure
        }
    }
}
