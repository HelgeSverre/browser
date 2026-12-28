/// The operation of a bytecode instruction.
///
/// `format` lists the operands of each one in order. The assembler, the disassembler and the verifier
/// follow it, so an instruction is described there and nowhere else. A register comes first where one
/// receives a result.
///
/// The loop reads the byte of an instruction as a case without a check. That is valid because the raw
/// values count up from 0 and the verifier accepts no other byte.
enum JSOpcode: UInt8, CaseIterable {
    // MARK: Moves
    case loadConstant
    case loadUndefined
    case loadNull
    case loadTrue
    case loadFalse
    case move
    /// Throws the ReferenceError for the use of a name before its declaration.
    case throwUninitialized
    /// Throws the TypeError for the assignment of a constant.
    case throwConstantAssignment
    /// Throws a ReferenceError with a message.
    case throwReferenceError

    // MARK: Arithmetic
    case add
    case subtract
    case multiply
    case divide
    case remainder
    case power
    case bitwiseAnd
    case bitwiseOr
    case bitwiseXor
    case leftShift
    case rightShift
    case unsignedRightShift

    // The same with a number on the right.
    case addNumber
    case subtractNumber
    case multiplyNumber
    case divideNumber
    case remainderNumber
    case bitwiseAndNumber
    case bitwiseOrNumber
    case bitwiseXorNumber
    case leftShiftNumber
    case rightShiftNumber
    case unsignedRightShiftNumber

    case negate
    case bitwiseNot
    case not
    case typeOf
    case toNumber
    case toNumeric
    /// Adds or subtracts one, after `toNumeric`, in place.
    case increment
    case decrement
    /// The same, and stores the converted old value in the first register. If both are the same
    /// register, it keeps the old value.
    case postIncrement
    case postDecrement

    // MARK: Comparison
    case less
    case greater
    case lessOrEqual
    case greaterOrEqual
    case strictlyEqual
    case strictlyNotEqual
    case looselyEqual
    case looselyNotEqual
    case instanceOf
    case isIn

    // MARK: Branches
    case jump
    case jumpIfTrue
    case jumpIfFalse
    case jumpIfNullish
    case jumpIfNotNullish
    // Any comparison with NaN is false, so the negated forms jump where the opposite operator does not.
    case jumpIfLess
    case jumpIfNotLess
    case jumpIfGreater
    case jumpIfNotGreater
    case jumpIfLessOrEqual
    case jumpIfNotLessOrEqual
    case jumpIfGreaterOrEqual
    case jumpIfNotGreaterOrEqual
    case jumpIfStrictlyEqual
    case jumpIfStrictlyNotEqual

    // The same with a number on the right.
    case jumpIfLessNumber
    case jumpIfNotLessNumber
    case jumpIfGreaterNumber
    case jumpIfNotGreaterNumber
    case jumpIfLessOrEqualNumber
    case jumpIfNotLessOrEqualNumber
    case jumpIfGreaterOrEqualNumber
    case jumpIfNotGreaterOrEqualNumber
    case jumpIfStrictlyEqualNumber
    case jumpIfStrictlyNotEqualNumber
    /// Jumps unless a value is `undefined`, which is when a pattern uses its default.
    case jumpIfNotUndefined

    /// Jumps to the clause of a `switch` whose tests are all numbers. The table has one entry for each
    /// integer of a range.
    case switchInteger
    /// The same with a sorted table of the numbers, for tests that are far apart.
    case switchNumber

    /// Jumps back and charges the steps of one iteration. Nothing else jumps back, so no code runs
    /// for ever without charging.
    case loop

    // MARK: Variables
    // The names that live in environment records, those of enclosing functions and global ones.
    case getVariable
    /// Resolves a bare identifier call, returning both the function and any `with` receiver.
    case getCallVariable
    /// `typeof name`, which accepts a name that is not defined.
    case typeOfVariable
    /// Assigns a name that nothing else can declare or delete after the assignment has begun.
    case setVariable
    /// Finds where a name is, for an assignment whose value can run any code.
    case resolveVariable
    /// The same, and reads the value into the first register.
    case resolveAndGetVariable
    /// Assigns a name where one of the instructions above has found it.
    case setResolvedVariable
    /// Gives a name of the innermost record its first value.
    case initializeVariable
    // As for a register. The first register receives the new or the old value.
    case incrementVariable
    case decrementVariable
    case postIncrementVariable
    case postDecrementVariable
    /// Assigns the function of a block to the `var` of the function around it.
    case hoistFunction
    /// The same for the property of the global object that is the variable of a script.
    case hoistGlobalFunction
    /// `delete name` for a name that the function does not declare.
    case deleteVariable
    /// The `this` of the function around an arrow function.
    case getOuterThis
    /// The `new.target` of the function around an arrow function.
    case getOuterNewTarget
    /// `import.meta` of the module around the function.
    case importMeta

    // MARK: Environment records
    case pushScope
    case pushWith
    case popScope
    /// Goes on in a copy of the innermost record, so that closures keep the one of this iteration.
    case copyScope

    // MARK: Members
    /// Reads a property under a name that is no canonical number.
    case getNamed
    /// The same for the name `length`, which arrays and strings answer themselves.
    case getLength
    case setNamed
    case getElement
    case setElement
    case getPrivate
    case setPrivate
    /// `#name in object`.
    case hasPrivate
    /// Makes the constructor and the prototype of a class, which take the first two registers of the
    /// window. The first one has the superclass before, if the class extends one.
    case beginClass
    /// Converts the computed key of a member of a class. The count is 1 for a static one.
    case classKey
    /// Gives the class its members. Behind the constructor and the prototype the window has the computed
    /// keys. The value is the constructor.
    case finishClass
    /// Whether assignments that fail throw, for an expression that is stricter than its function.
    case setStrict
    /// Where the lookup of a `super` property starts: the prototype of the home object, which can be null.
    case getSuperBase
    // The object with the property and the receiver of a getter or setter are in two registers.
    case getSuperNamed
    case getSuper
    case setSuper
    /// The superclass of the derived constructor that runs, which `super()` calls, or null.
    case getSuperConstructor
    /// Moves the object that the superclass has made to `this`, and gives it the fields of the class.
    /// Throws if there is a `this` already.
    case bindThis
    /// The same in an arrow function, for the constructor around it. The register keeps the object.
    case bindOuterThis
    /// Throws unless the derived constructor has got its `this`.
    case checkThis
    /// `delete object[key]`.
    case deleteMember
    /// The property key for a value, if several instructions use it. Throws if the first operand has no
    /// properties.
    case toPropertyKey

    // MARK: Literals
    // Every instruction with a window moves the values out of it.
    /// An array with the values of a window.
    case newArray
    case appendElements
    /// Adds what iterating a value gives.
    case appendSpread
    case appendHoles
    /// An empty object with room for a number of properties.
    case newObject
    /// An object with the values of a window under the names of a literal.
    case newObjectFromPlan
    /// Adds a property of an object literal, whose key is in the source.
    case defineProperty
    /// The same with the property key in a register.
    case defineComputedProperty
    case newFunction
    case newRegExp
    /// Adds a substitution of a template and the text behind it to a string.
    case appendSubstitution
    /// The array of strings that a tagged template passes to its function.
    case templateObject
    /// The promise of `import()`. The window has the specifier, and the options if there are any.
    case dynamicImport

    // MARK: Calls
    // The window of a call has the function, the receiver and the arguments. The function that is called
    // gets it as the start of its own registers. All instructions that enter a function have the same
    // length, so that a `return` knows where its caller goes on.
    /// Calls a function without a receiver.
    case call
    case callMethod
    /// Reads a named property of the receiver in the window and calls it with the arguments behind it.
    case callNamed
    /// Calls a function with the elements of an array, which the window has instead of the arguments.
    case callWithSpread
    /// Calls `apply` with an array literal. The window has the elements instead of the array, which is
    /// created only if the function is another one.
    case applyElements
    /// The same for `apply` of `Reflect`, which gets the function and the receiver before the array.
    case applyElementsTo
    /// The window has the constructor, a free register and the arguments.
    case construct
    case constructWithSpread
    /// Constructs an object of the superclass for a derived constructor. The window has the superclass,
    /// `new.target` and the arguments.
    case superCall
    case superCallWithSpread
    /// Calls `match` with a pattern of the source, without creating an object for the pattern, and jumps.
    /// Goes on if the window has another function or receiver.
    case matchPattern

    // MARK: Iteration
    // An iteration lives in two registers: the iterator and its `next` method, or an array that nothing
    // can see being iterated and the index of its next element. The first one is `undefined` once the
    // iteration has ended or failed, and then nothing closes it.
    case getIterator
    /// Stores the next value, or jumps if there is none.
    case iteratorNext
    /// Stores the next value, or `undefined` if there is none, for an element of an array pattern.
    case iteratorValue
    /// Stores an array of all values that are left.
    case iteratorRest
    /// Calls `return` of an iterator that code leaves before its end.
    case iteratorClose
    // The code of an iteration that waits for each result has an `await` between these instructions.
    /// Opens an iteration that waits, also of a value that only has an iterator which does not.
    case getAsyncIterator
    /// Calls `next` for a loop and stores what it returns.
    case asyncNext
    /// Replaces the result of an iterator by its value, or jumps if there is none. The count says whether
    /// it then has the value of the end.
    case iteratorResult
    /// Calls `return` of an iterator and stores what it returns, or jumps if there is no such method.
    case asyncClose
    /// Throws if the result of `return` is no object. With the count 1 it always throws, because an
    /// iterator that a generator delegates to has no `throw`.
    case checkClosed
    /// Stores what enumerates the property names of a value for `for…in`.
    case forInStart
    /// Stores the next name, or jumps if there is none.
    case forInNext

    // MARK: Patterns
    /// Throws if a value has no properties. The count says for which use: 0 to destructure it, 1 to
    /// assign a property of it.
    case requireObject
    /// An object with the enumerable properties of a value, except those whose keys are in a window.
    case restObject

    // MARK: Coroutines
    // Each instruction that stops the function names the first register that has only temporaries which
    // nothing reads again.
    /// Stops a generator function in front of its statements and returns the generator to the caller.
    case createGenerator
    /// Stops the generator and hands the value of the register over. The register gets the value that the
    /// generator is resumed with. For `next` it goes on at the jump, for `return` behind this
    /// instruction, where it leaves its statements, and `throw` throws the value here.
    case yield
    /// Resumes the iterator of a delegation and stops the generator with its result. It runs again each
    /// time that the generator is resumed. After the last result it goes on as `yield` does.
    case yieldStar
    case returnGenerator
    /// Stops an async function until the value of the register has settled. The register gets the result,
    /// or the instruction throws the reason of a rejection. The first `await` returns to the caller.
    case await
    /// Resolves the promise of an async function.
    case returnAsync
    /// Settles the promise of the oldest request to an async generator with the value of the register,
    /// which has settled itself. Goes on with the next request the way `yield` does, or stops the
    /// generator until there is one.
    case yieldAsync
    /// Calls the method of a delegation that the number in the second register stands for, with the value
    /// of the first one, and stores the result there. Jumps if the iterator has no such method.
    case delegate
    case returnAsyncGenerator

    // MARK: Completion
    case `return`
    case `throw`
    /// Ends a `finally` block. Its registers hold how the block was entered and a value. It throws the
    /// error again that entered it, and otherwise goes on, where jumps compare the first register.
    case endFinally
    // A resource lives in two registers: the value and the method that disposes of it, which is
    // `undefined` if there is nothing to do.
    /// Finds the method for the value of a resource.
    case getDisposer
    /// Disposes of the resources in a window, the last one first, at the start of a `finally` block with
    /// the registers of the first operand. An error replaces the way in which the block was entered.
    case dispose
    // In a scope with resources whose disposal takes an `await`, each has a third register: whether its
    // method returns something to wait for, or `undefined` if there is no resource.
    /// Finds the method for the value of such a resource. The second count is 1 for `await using`.
    case getAsyncDisposer
    /// Disposes of the resources in a window until there is something to wait for, and stores that. Jumps
    /// after the last one. The window starts with two registers that keep whether a wait is still due and
    /// whether there has been one.
    case disposeNext
    /// Makes the value in a register an error that a disposal has thrown.
    case disposalFailed
}

/// What the word of an operand means.
enum JSOperandKind {
    /// A register that the instruction reads, as its distance from register 0 in bytes.
    case source
    /// A register that it writes. It reads its sources first, so they can be the same register.
    case destination
    /// A register that it reads and then writes.
    case update
    /// A constant, as its distance from the first one in bytes.
    case constant
    /// The same for a constant that is a number.
    case number
    /// The distance to a later instruction in words, from the start of this one.
    case jump
    /// The same to an earlier instruction, or to this one.
    case backJump
    /// A positive number of steps to charge.
    case cost
    /// The first register of a window, which only this instruction uses. A count follows.
    case window
    /// The registers of a window, or how many of something there are.
    case count
    /// The arguments in a window, which has the function and the receiver in front of them.
    case arguments
    /// An index into `JSBytecode.names`.
    case name
    /// An index into `JSBytecode.properties`.
    case property
    /// An index into `JSBytecode.plans`.
    case plan
    /// An index into `JSBytecode.functions`.
    case function
    /// An index into `JSBytecode.patterns`.
    case pattern
    /// A `JSReadCache` that no other instruction uses, as its distance from the first one in bytes.
    case readCache
    /// The same for a `JSWriteCache`.
    case writeCache
    /// A `JSEnvironmentSite`, as its distance from the first one in bytes.
    case variable
    /// An index into `JSBytecode.blocks`.
    case block
    /// An index into `JSBytecode.expressions`.
    case expression
    /// An index into `JSBytecode.templates`.
    case template
    /// The first of two registers that follow each other, which the instruction reads and writes.
    case pair
    /// The first word of a table in `JSBytecode.jumpTables`.
    case table
}

extension JSOpcode {
    struct Format {
        let operands: [JSOperandKind]
        /// Whether the next instruction can run after this one.
        let continues: Bool

        fileprivate init(_ operands: JSOperandKind..., continues: Bool = true) {
            self.operands = operands
            self.continues = continues
        }

        /// The words of an instruction, with the one of the opcode.
        var length: Int { 1 + operands.count }
    }

    var format: Format { Self.formats[Int(rawValue)] }

    private static let formats = allCases.map(\.describedFormat)

    private var describedFormat: Format {
        switch self {
        case .loadConstant: Format(.destination, .constant)
        case .loadUndefined, .loadNull, .loadTrue, .loadFalse: Format(.destination)
        case .move: Format(.destination, .source)
        case .throwUninitialized, .throwConstantAssignment, .throwReferenceError:
            Format(.constant, continues: false)
        case .add, .subtract, .multiply, .divide, .remainder, .power, .bitwiseAnd, .bitwiseOr, .bitwiseXor,
            .leftShift, .rightShift, .unsignedRightShift, .less, .greater, .lessOrEqual, .greaterOrEqual,
            .strictlyEqual, .strictlyNotEqual, .looselyEqual, .looselyNotEqual, .instanceOf, .isIn:
            Format(.destination, .source, .source)
        case .addNumber, .subtractNumber, .multiplyNumber, .divideNumber, .remainderNumber,
            .bitwiseAndNumber, .bitwiseOrNumber, .bitwiseXorNumber, .leftShiftNumber, .rightShiftNumber,
            .unsignedRightShiftNumber:
            Format(.destination, .source, .number)
        case .negate, .bitwiseNot, .not, .typeOf, .toNumber, .toNumeric: Format(.destination, .source)
        case .increment, .decrement: Format(.update)
        case .postIncrement, .postDecrement: Format(.destination, .update)
        case .jump: Format(.jump, continues: false)
        case .jumpIfTrue, .jumpIfFalse, .jumpIfNullish, .jumpIfNotNullish, .jumpIfNotUndefined:
            Format(.source, .jump)
        case .switchInteger, .switchNumber: Format(.source, .table, continues: false)
        case .getIterator, .getAsyncIterator: Format(.pair, .source)
        case .asyncNext: Format(.destination, .pair)
        case .iteratorResult: Format(.update, .count, .jump)
        case .asyncClose: Format(.destination, .pair, .jump)
        case .checkClosed: Format(.source, .count)
        case .iteratorNext: Format(.destination, .pair, .jump)
        case .iteratorValue, .iteratorRest: Format(.destination, .pair)
        case .iteratorClose, .endFinally, .getDisposer: Format(.pair)
        case .dispose: Format(.pair, .window, .count)
        case .getAsyncDisposer: Format(.window, .count, .count)
        case .disposeNext: Format(.destination, .pair, .window, .count, .jump)
        case .disposalFailed: Format(.pair, .source)
        case .forInStart: Format(.destination, .source)
        case .forInNext: Format(.destination, .source, .jump)
        case .requireObject: Format(.source, .count)
        case .restObject: Format(.destination, .source, .window, .count)
        case .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater, .jumpIfLessOrEqual,
            .jumpIfNotLessOrEqual, .jumpIfGreaterOrEqual, .jumpIfNotGreaterOrEqual, .jumpIfStrictlyEqual,
            .jumpIfStrictlyNotEqual:
            Format(.source, .source, .jump)
        case .jumpIfLessNumber, .jumpIfNotLessNumber, .jumpIfGreaterNumber, .jumpIfNotGreaterNumber,
            .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber, .jumpIfGreaterOrEqualNumber,
            .jumpIfNotGreaterOrEqualNumber, .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber:
            Format(.source, .number, .jump)
        case .getNamed, .getLength: Format(.destination, .source, .name, .readCache)
        case .setNamed: Format(.source, .name, .source, .writeCache)
        case .getElement, .deleteMember, .toPropertyKey: Format(.destination, .source, .source)
        case .setElement: Format(.source, .source, .source)
        case .getPrivate: Format(.destination, .source, .variable)
        case .setPrivate: Format(.source, .variable, .source)
        case .hasPrivate: Format(.destination, .source, .variable)
        case .beginClass: Format(.window, .count, .expression)
        case .classKey: Format(.destination, .source, .count)
        case .finishClass: Format(.destination, .window, .count, .expression)
        case .setStrict: Format(.count)
        case .getSuperBase, .getSuperConstructor: Format(.destination)
        case .bindThis: Format(.update)
        case .bindOuterThis: Format(.source)
        case .checkThis: Format()
        case .getSuperNamed: Format(.destination, .source, .name, .source, .readCache)
        case .getSuper: Format(.destination, .source, .source, .source)
        case .setSuper: Format(.source, .source, .source, .source)
        case .newArray: Format(.destination, .window, .count)
        case .appendElements: Format(.source, .window, .count)
        case .appendSpread: Format(.source, .source)
        case .appendHoles: Format(.source, .count)
        case .newObject: Format(.destination, .count)
        case .newObjectFromPlan: Format(.destination, .window, .count, .plan)
        case .defineProperty: Format(.source, .property, .source)
        case .defineComputedProperty: Format(.source, .property, .source, .source)
        case .newFunction: Format(.destination, .function)
        case .newRegExp: Format(.destination, .pattern)
        case .appendSubstitution: Format(.update, .source, .constant)
        case .templateObject: Format(.destination, .template)
        case .dynamicImport: Format(.destination, .window, .count)
        case .loop: Format(.backJump, .cost, continues: false)
        case .getVariable, .typeOfVariable, .resolveVariable, .incrementVariable, .decrementVariable,
            .postIncrementVariable, .postDecrementVariable, .deleteVariable:
            Format(.destination, .variable)
        case .getCallVariable: Format(.destination, .destination, .variable)
        case .setVariable, .initializeVariable: Format(.variable, .source)
        case .resolveAndGetVariable: Format(.destination, .destination, .variable)
        case .setResolvedVariable: Format(.variable, .source, .source)
        case .hoistFunction, .hoistGlobalFunction: Format(.name, .source)
        case .getOuterThis, .getOuterNewTarget, .importMeta: Format(.destination)
        case .pushScope: Format(.block)
        case .pushWith: Format(.source)
        case .popScope, .copyScope: Format()
        case .call, .callMethod, .callWithSpread, .applyElements, .applyElementsTo, .construct,
            .constructWithSpread, .superCall, .superCallWithSpread:
            Format(.destination, .window, .arguments)
        case .callNamed: Format(.destination, .window, .arguments, .name, .readCache)
        case .matchPattern: Format(.destination, .window, .count, .pattern, .jump)
        case .createGenerator: Format(.count)
        case .yield, .yieldAsync: Format(.update, .count, .jump)
        case .delegate: Format(.update, .pair, .source, .jump)
        case .yieldStar: Format(.update, .pair, .count, .jump)
        case .await: Format(.update, .count)
        case .return, .throw, .returnGenerator, .returnAsync, .returnAsyncGenerator:
            Format(.source, continues: false)
        }
    }
}

/// The name of a property, with the key that caches compare.
struct JSPropertyName {
    let text: JSString
    let packed: PackedASCII?
    let value: JSValue

    init(text: JSString, packed: PackedASCII?) {
        self.text = text
        self.packed = packed
        self.value = .string(text)
    }
}

/// An object literal that is created with all of its values at once.
struct JSObjectPlan {
    var shape: JSLiteralPlan
    let count: Int
    let slotClass: UInt8
    /// The positions of methods that need the object as their home object.
    let methods: [Int]

    /// Nil if the literal needs its properties defined one by one.
    init?(_ properties: [JSPropertyNode]) {
        guard !properties.isEmpty, let shape = JSLiteralPlan(properties) else { return nil }
        self.shape = shape
        count = properties.count
        slotClass = JSSlotBuffer.sizeClass(for: count)
        methods = properties.indices.filter { index in
            if case .function(let node) = properties[index].value { return node.needsHomeObject }
            return false
        }
    }
}

/// What the instructions of a function refer to besides registers and constants.
struct JSCodeTables {
    var names: [JSPropertyName] = []
    var properties: [JSPropertyNode] = []
    var plans: [JSObjectPlan] = []
    var functions: [JSFunctionNode] = []
    var patterns: [JSRegExpState] = []
    var expressions: [JSExpression] = []
    var templates: [JSTemplateSite] = []
    var blocks: [JSBlockEnvironment] = []
    var variables: [JSEnvironmentSite] = []
    var callees: [JSCallee] = []
    var handlers: [JSExceptionHandler] = []
    var jumpTables: [Int32] = []
    var readCacheCount = 0
    var writeCacheCount = 0
}

/// The expression that an instruction calls, for the error of a value that is no function.
struct JSCallee {
    let word: Int
    let syntax: JSExpression
}

/// A part of the code and what an error that leaves it runs.
///
/// The handlers of a function are in the order in which an error tries them: one inside of another one
/// comes first.
struct JSExceptionHandler {
    enum Kind: UInt8 {
        /// Stores the value of the error in the register and goes on at the target.
        case `catch`
        /// The same for a `finally` block, whose register is the first of two: the second one gets the
        /// value, and the first one the number that stands for an error.
        case finally
        /// Closes the iteration in the two registers and passes the error on.
        case close
    }

    /// The words of the first instruction and behind the last one.
    var start: Int32
    var end: Int32
    /// The word where a `catch` or `finally` goes on.
    var target: Int32
    /// A register as an operand has it, a distance in bytes.
    var register: Int32
    /// The environment records of the frame that are entered at the target.
    var scopeDepth: Int32
    var kind: Kind

    /// What the first register of a `finally` block holds when an error has entered the block. The
    /// compiler numbers every other way into the block from 2 on, and 0 is the end of the `try` block.
    static let thrownCompletion = 1.0
}

/// How a function can be entered and what that takes.
struct JSBytecodeEntry {
    /// Whether a call can enter it. A class only takes `new`.
    var isCallable = true
    /// Whether `new` can enter it.
    var isConstructor = false
    /// Whether `new` leaves it to the superclass to make the object. The receiver is `undefined` until then.
    var isDerived = false
    /// The constructor of a class that extends another one and declares none. A call moves the arguments
    /// into the window of the `superCall` that its code starts with.
    var forwardsArguments = false
    /// Every call returns an object and uses no receiver.
    var returnsObject = false
    /// A call returns a promise, also when the function throws.
    var isAsync = false
    /// A call creates a generator before running its body.
    var isGenerator = false
    /// A call returns an async generator.
    var isAsyncGenerator = false
    /// The register behind the parameters, and behind the array of `takesRest`, receives an object with all
    /// arguments.
    var takesArguments = false
    /// The elements of that object stand for the parameters, which are in the record of the function.
    var mirrorsParameters = false
    /// The register behind the parameters receives an array of the arguments without a parameter.
    var takesRest = false
    /// The register that receives the `new.target` of a function that `new` has entered.
    var newTargetRegister: Int?

    /// Whether a call has to pass the arguments that have no parameter.
    var takesEveryArgument: Bool { takesArguments || takesRest }
}

/// The record that a call of a function enters before its first instruction.
struct JSFunctionEnvironment {
    let block: JSBlockEnvironment
    /// Whether closures read `this` there.
    let holdsReceiver: Bool
    /// Whether they read the function object or `new.target` there.
    let holdsFunction: Bool
}

/// Values at an address that stays the same, so that reading one counts no references for the others.
struct JSCodeTable<Element> {
    let start: UnsafeMutablePointer<Element>
    let count: Int

    fileprivate init(_ elements: [Element]) {
        count = elements.count
        start = Self.allocate(count)
        guard count > 0 else { return }
        elements.withUnsafeBufferPointer {
            start.initialize(from: $0.baseAddress.unsafelyUnwrapped, count: $0.count)
        }
    }

    fileprivate init(repeating element: Element, count: Int) {
        self.count = count
        start = Self.allocate(count)
        start.initialize(repeating: element, count: count)
    }

    /// Most tables of a function are empty. They need no memory, but an address.
    private static func allocate(_ count: Int) -> UnsafeMutablePointer<Element> {
        guard count == 0 else { return .allocate(capacity: count) }
        return UnsafeMutableRawPointer(bitPattern: MemoryLayout<Element>.alignment).unsafelyUnwrapped
            .assumingMemoryBound(to: Element.self)
    }

    fileprivate func deallocate() {
        guard count > 0 else { return }
        start.deinitialize(count: count)
        start.deallocate()
    }

    /// The element at an operand that is an index.
    @inline(__always)
    subscript(index: Int32) -> UnsafeMutablePointer<Element> { start + Int(index) }

    /// The element at an operand that is a distance in bytes.
    @inline(__always)
    func element(at distance: Int32) -> UnsafeMutablePointer<Element> {
        (UnsafeMutableRawPointer(start) + Int(distance)).assumingMemoryBound(to: Element.self)
    }
}

/// A function body as a flat list of instructions.
///
/// An instruction is a word with the opcode in its low byte, and one word for each operand. The rest
/// of the first word is zero. All of it is plain memory at a fixed address, so running code counts no
/// references for it.
final class JSBytecode {
    /// The name that traces show.
    let name: String?
    let strict: Bool
    /// The script or module that defined the function.
    let referrer: JSDynamicImportReferrer?
    /// The first registers receive the arguments.
    let parameterCount: Int
    let registerCount: Int
    /// The function or its closures read `this` or the function object.
    let needsReceiver: Bool
    /// What `JSInterpreter.charge` takes when the body starts.
    let entrySteps: Int
    let words: UnsafeMutablePointer<Int32>
    let wordCount: Int
    /// Primitive values. An object would escape the collection of cycles here.
    let constants: UnsafeMutablePointer<JSValue>
    let constantCount: Int
    let sites: JSCodeSites
    let names: JSCodeTable<JSPropertyName>
    let properties: JSCodeTable<JSPropertyNode>
    let plans: JSCodeTable<JSObjectPlan>
    let functions: JSCodeTable<JSFunctionNode>
    let patterns: JSCodeTable<JSRegExpState>
    let expressions: JSCodeTable<JSExpression>
    let templates: JSCodeTable<JSTemplateSite>
    let blocks: JSCodeTable<JSBlockEnvironment>
    let variables: JSCodeTable<JSEnvironmentSite>
    let readCaches: JSCodeTable<JSReadCache>
    let writeCaches: JSCodeTable<JSWriteCache>
    let handlers: JSCodeTable<JSExceptionHandler>
    /// The tables of the `switch` instructions, one behind the other. A distance in one counts words
    /// from the start of its instruction.
    ///
    /// `switchInteger`: the lowest integer, the number of entries, the distance if no entry applies, and
    /// the distance for each integer. `switchNumber`: the number of entries, the distance if none
    /// applies, and for each entry the two halves of a number and its distance, in ascending order.
    let jumpTables: JSCodeTable<Int32>
    /// Nil if no name or `this` value has to outlive the frame.
    let environment: UnsafeMutablePointer<JSFunctionEnvironment>?
    let entry: JSBytecodeEntry
    var isAsync: Bool { entry.isAsync }
    /// Whether a call only has to fill the registers.
    let isCalledPlainly: Bool
    /// The same if the receiver is an object.
    var isCalledPlainlyOnObjects: Bool
    /// The same for a getter that runs to completion without suspending.
    let isPlainGetter: Bool
    /// The same for `new`.
    let isConstructedPlainly: Bool
    /// Number of times this bytecode has been entered. Used by the baseline JIT tiering threshold.
    var callCount: UInt32 = 0
    /// Entry point of compiled ARM64 code for this bytecode, or nil while interpreted.
    var jitEntry: UnsafeRawPointer? = nil
    /// Native byte offset from `jitEntry` for each bytecode word (`UInt32.max` for operand words).
    var jitOffsets: UnsafeMutablePointer<UInt32>? = nil
    /// Keeps the executable memory pool owning `jitEntry` alive if this bytecode outlives its
    /// originating `JSInterpreter` (for example, when a parsed program is reused across contexts).
    var jitCodePool: JSJITCodePool? = nil
    /// Whether JIT compilation has already been attempted for this bytecode.
    var jitAttempted: Bool = false
    /// Fallback calls executed while this bytecode ran under the baseline JIT (used for `.auto` deopt).
    var jitSlowCalls: UInt32 = 0
    /// Fast-path progress ticks (JIT entries and periodic 64-step loop polls) for `.auto` deopt ratio.
    var jitFastTicks: UInt32 = 0
    /// Whether compiled ARM64 code for this bytecode may touch callee-saved FP registers `d8..d15`
    /// (true when it has promoted loops or direct JIT-to-JIT call sites).
    var jitUsesCalleeSavedFP: Bool = false
    /// Whether compiled ARM64 code is a small straight-line leaf (no loops, no calls, small body)
    /// where interpreted callers stay in the interpreter in `.auto` mode to avoid trampoline bounce.
    var jitIsSmallLeaf: Bool = false
    /// Entry point of Tier-2 optimizing ARM64 code for this bytecode, or nil while not Tier-2 compiled.
    var jitTier2Entry: UnsafeRawPointer? = nil
    /// Speculative deoptimization metadata table for `jitTier2Entry`, or nil when unused.
    var jitTier2DeoptTable: JSJITDeoptTable? = nil
    /// Lazily allocated Tier-2 profiling feedback (nil for cold functions).
    var tier2Feedback: JSTier2Feedback? = nil
    /// Number of speculative Tier-2 deoptimizations experienced by this bytecode.
    var tier2DeoptCount: UInt32 = 0
    private let callees: [JSCallee]

    /// The registers in front of register 0, which every call provides.
    static let thisRegister = -1
    static let functionRegister = -2
    /// The words of an instruction that enters a function.
    @inline(__always)
    static var callLength: Int { 4 }
    @inline(__always)
    static var getNamedLength: Int { 5 }
    @inline(__always)
    static var callNamedLength: Int { 6 }
    @inline(__always)
    static var createGeneratorLength: Int { 2 }
    @inline(__always)
    static var yieldLength: Int { 4 }
    @inline(__always)
    static var yieldStarLength: Int { 5 }
    @inline(__always)
    static var awaitLength: Int { 3 }

    init(
        name: String?,
        strict: Bool,
        referrer: JSDynamicImportReferrer?,
        words: [Int32],
        constants: [JSValue],
        tables: JSCodeTables = JSCodeTables(),
        positions: [JSPositionEntry] = [],
        registerCount: Int,
        parameterCount: Int,
        needsReceiver: Bool = false,
        environment: JSFunctionEnvironment? = nil,
        entry: JSBytecodeEntry = JSBytecodeEntry(),
        entrySteps: Int = 1
    ) {
        wordCount = words.count
        self.words = Self.copy(words)
        constantCount = constants.count
        self.constants = Self.copy(constants)
        sites = JSCodeSites(name: name, positions)
        names = JSCodeTable(tables.names)
        properties = JSCodeTable(tables.properties)
        plans = JSCodeTable(tables.plans)
        functions = JSCodeTable(tables.functions)
        patterns = JSCodeTable(tables.patterns)
        expressions = JSCodeTable(tables.expressions)
        templates = JSCodeTable(tables.templates)
        blocks = JSCodeTable(tables.blocks)
        variables = JSCodeTable(tables.variables)
        handlers = JSCodeTable(tables.handlers)
        jumpTables = JSCodeTable(tables.jumpTables)
        self.environment = environment.map {
            let pointer = UnsafeMutablePointer<JSFunctionEnvironment>.allocate(capacity: 1)
            pointer.initialize(to: $0)
            return pointer
        }
        self.entry = entry
        let fillsRegistersOnly = !entry.takesEveryArgument && environment == nil
        isCalledPlainlyOnObjects = fillsRegistersOnly && entry.isCallable
        isCalledPlainly = isCalledPlainlyOnObjects && (strict || !needsReceiver)
        isPlainGetter = isCalledPlainlyOnObjects && !entry.isAsync && !entry.isGenerator
        isConstructedPlainly = fillsRegistersOnly && entry.isConstructor
        callees = tables.callees
        readCaches = JSCodeTable(repeating: JSReadCache(), count: tables.readCacheCount)
        writeCaches = JSCodeTable(repeating: JSWriteCache(), count: tables.writeCacheCount)
        self.name = name
        self.strict = strict
        self.referrer = referrer
        self.parameterCount = parameterCount
        self.registerCount = registerCount
        self.needsReceiver = needsReceiver
        self.entrySteps = entrySteps
    }

    private static func copy<Element>(_ elements: [Element]) -> UnsafeMutablePointer<Element> {
        let start = UnsafeMutablePointer<Element>.allocate(capacity: max(elements.count, 1))
        elements.withUnsafeBufferPointer {
            if let first = $0.baseAddress { start.initialize(from: first, count: $0.count) }
        }
        return start
    }

    deinit {
        words.deallocate()
        constants.deinitialize(count: constantCount)
        constants.deallocate()
        names.deallocate()
        properties.deallocate()
        plans.deallocate()
        functions.deallocate()
        patterns.deallocate()
        expressions.deallocate()
        templates.deallocate()
        blocks.deallocate()
        variables.deallocate()
        handlers.deallocate()
        jumpTables.deallocate()
        if let environment {
            environment.deinitialize(count: 1)
            environment.deallocate()
        }
        for index in 0..<readCaches.count { readCaches.start[index].removeAll() }
        readCaches.deallocate()
        for index in 0..<writeCaches.count { writeCaches.start[index].removeAll() }
        writeCaches.deallocate()
        jitOffsets?.deallocate()
        jitTier2Entry = nil
        jitTier2DeoptTable = nil
        tier2Feedback = nil
    }

    /// Returns this bytecode's Tier-2 feedback store, allocating it lazily on first use.
    @inline(__always)
    func ensureTier2Feedback() -> JSTier2Feedback {
        if let existing = tier2Feedback { return existing }
        return allocateTier2Feedback()
    }

    @inline(never)
    private func allocateTier2Feedback() -> JSTier2Feedback {
        let created = JSTier2Feedback(for: self)
        tier2Feedback = created
        return created
    }

    /// The operand word of a register or constant.
    static func operand(ofValue index: Int) -> Int32 {
        Int32(index * MemoryLayout<JSValue>.stride)
    }

    /// The register or constant of an operand word, or nil if the word points between two of them.
    static func value(ofOperand word: Int32) -> Int? {
        let (index, rest) = Int(word).quotientAndRemainder(dividingBy: MemoryLayout<JSValue>.stride)
        return rest == 0 ? index : nil
    }

    /// What an instruction calls.
    func callee(of instruction: UnsafePointer<Int32>) -> JSExpression? {
        let word = instruction - UnsafePointer(words)
        return callees.first { $0.word == word }?.syntax
    }
}

/// What a trace shows of a function that runs as bytecode. A trace keeps this without the function.
final class JSCodeSites {
    let name: String?
    /// The source position of each instruction, in ascending order of `word`.
    private let positions: [JSPositionEntry]

    init(name: String?, _ positions: [JSPositionEntry]) {
        self.name = name
        self.positions = positions
    }

    /// The function and where the source has the statement or call of an instruction.
    func frame(at word: Int) -> JSSourceFrame {
        // The entry in front of the first one that starts later.
        var low = 0
        var high = positions.count
        while low < high {
            let middle = (low + high) / 2
            if positions[middle].word <= word { low = middle + 1 } else { high = middle }
        }
        return JSSourceFrame(
            functionName: name,
            position: low == 0 ? nil : positions[low - 1].position,
            function: ObjectIdentifier(self)
        )
    }
}

/// The source position of the instructions from `word` up to the next entry.
struct JSPositionEntry {
    let word: Int
    let position: JSSourcePosition?
}

/// An instruction in the words of a function, for code that inspects them.
struct JSInstruction {
    let start: Int
    let opcode: JSOpcode
    let operands: [(kind: JSOperandKind, word: Int32)]

    /// The first word of the next instruction.
    var end: Int { start + opcode.format.length }
}

extension JSBytecode {
    /// The instruction at a word, or nil if that is no opcode or the code ends too early.
    func instruction(at start: Int) -> JSInstruction? {
        guard start < wordCount, let byte = UInt8(exactly: words[start]),
            let opcode = JSOpcode(rawValue: byte), start + opcode.format.length <= wordCount
        else { return nil }
        let operands = opcode.format.operands.enumerated().map { ($1, words[start + 1 + $0]) }
        return JSInstruction(start: start, opcode: opcode, operands: operands)
    }
}
