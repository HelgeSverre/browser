enum JSVariableKind {
    case `var`
    case `let`
    case const
    case using
    case awaitUsing

    var isResource: Bool { self == .using || self == .awaitUsing }
    var isConstant: Bool { self == .const || isResource }
}

struct JSLexicalName {
    let name: String
    let isConstant: Bool
}

/// The declarations a scope instantiates before its statements run.
struct JSDeclarations {
    var lexicals: [JSLexicalName] = []
    var functions: [JSFunctionNode] = []

    var isEmpty: Bool { lexicals.isEmpty && functions.isEmpty }
}

final class JSFunctionNode {
    /// A slice keeps the shared script scalars alive without retaining the token cache.
    /// Dynamic functions parse the two wrapped strings independently.
    enum Source {
        case script(ArraySlice<Unicode.Scalar>)
        case dynamic(head: String, block: String)
    }

    var source: Source?

    var sourceText: String? {
        switch source {
        case .script(let scalars): return String(String.UnicodeScalarView(scalars))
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
    /// The constructor of a class that declares none.
    var isDefaultConstructor = false
    var name: String?
    /// Only a default export may declare an anonymous function.
    var declarationName: String { name ?? "*default*" }
    /// A name taken from the binding or property that an anonymous function is assigned to.
    var inferredName: String?
    /// A class field initializer or static block, where a direct `eval` may not mention `arguments`.
    var forbidsArguments = false
    /// The names bound by the parameter list, in source order.
    var parameters: [String] = []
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
    var bindsOwnName = false
    /// Methods and accessors cannot be constructed and own no `prototype` property.
    var isMethod = false
    /// The body, or an arrow function inside it, refers to `arguments` or calls `eval`.
    var usesArguments = false
    /// Annex B.3.3: a sloppy block-level declaration that also assigns the `var` of its function.
    var hoistsToVarScope = false
    var varNames: [String] = []
    var declarations = JSDeclarations()

    var isOrdinaryConstructor: Bool { !isArrow && !isMethod && !isGenerator && !isAsync }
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
    let privateName: String?
    let kind: Kind
    let isStatic: Bool
    /// The method, accessor or static block body, or the initializer of a field. Nil for a bare field.
    let function: JSFunctionNode?
}

final class JSClassNode {
    var name: String?
    var inferredName: String?
    var heritage: JSExpression?
    let constructor: JSFunctionNode
    var members: [JSClassMember] = []
    /// The private names the class body declares.
    var privateNames: [String] = []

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
    var body: [JSStatement] = []
    var sourceName: String?
    var strict = false
    var varNames: [String] = []
    var declarations = JSDeclarations()
    var moduleImports: [JSImportEntry] = []
    var moduleExports: [JSExportEntry] = []
    var moduleRequests: [JSModuleRequest] = []
}

final class JSBlockNode {
    var statements: [JSStatement]
    var declarations: JSDeclarations

    init(statements: [JSStatement], declarations: JSDeclarations = JSDeclarations()) {
        self.statements = statements
        self.declarations = declarations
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

struct JSVariableDeclarator {
    /// The bound name. Empty when `pattern` is set.
    let name: String
    let pattern: JSPattern?
    let initializer: JSExpression?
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
        case .target(.identifier(let name)): return [name]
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

indirect enum JSExpression {
    case literal(JSValue)
    case identifier(String)
    case this
    /// `nil` elements are holes.
    case array([JSExpression?])
    case object([JSPropertyNode])
    case template([JSString], [JSExpression])
    case taggedTemplate(JSExpression, JSTemplateSite, [JSExpression])
    case conditional(JSExpression, JSExpression, JSExpression)
    case function(JSFunctionNode)
    case unary(String, JSExpression)
    case `await`(JSExpression)
    case `yield`(JSExpression?)
    case yieldStar(JSExpression)
    case importMeta
    /// `import(specifier[, options])`.
    case dynamicImport(JSExpression, JSExpression?)
    case binary(JSExpression, String, JSExpression)
    case sequence([JSExpression])
    case assignment(JSExpression, String, JSExpression)
    case member(JSExpression, JSExpression)
    case call(JSExpression, [JSExpression], JSSourcePosition?)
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
    case regExp(JSString, JSRegExpProgram)
    /// `object.#name`.
    case privateMember(JSExpression, String)
    case optionalPrivateMember(JSExpression, String)
    /// `#name in object`.
    case privateIn(String, JSExpression)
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
        perIteration: [JSLexicalName]
    )
    case forIn(
        kind: JSVariableKind?,
        target: JSPattern,
        object: JSExpression,
        body: JSStatement,
        iteration: JSIterationKind
    )
    case `break`(JSString?)
    case `continue`(JSString?)
    case `throw`(JSExpression)
    case `try`(JSBlockNode, parameter: JSPattern?, handler: JSBlockNode?, finalizer: JSBlockNode?)
    case `switch`(JSExpression, [JSSwitchCase], JSDeclarations)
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
}
