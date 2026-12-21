/// Declare a parameter once and use the same declaration to retrieve its typed value.
public protocol CommandParameter: Sendable {
    var definition: ParameterDefinition { get }
}

/// Shared metadata for parsing, help and completion. Distinct declarations have distinct keys,
/// even when sibling commands happen to use the same spelling.
public final class ParameterDefinition: Sendable, Hashable {
    enum Kind {
        case flag
        case option(valueName: String, repeatable: Bool, implicitValue: (any Sendable)? = nil)
        case values(names: [String])
        case argument(required: Bool)
        case remaining(passthrough: Bool)
    }

    let name: String
    let short: Character?
    let help: String
    let kind: Kind
    let convert: @Sendable (String) -> (any Sendable)?

    fileprivate init(
        _ name: String,
        short: Character? = nil,
        help: String,
        kind: Kind,
        convert: @escaping @Sendable (String) -> (any Sendable)? = { $0 }
    ) {
        self.name = name
        self.short = short
        self.help = help
        self.kind = kind
        self.convert = convert
    }

    public static func == (lhs: ParameterDefinition, rhs: ParameterDefinition) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    var spellings: [String] {
        switch kind {
        case .flag, .option, .values: (short.map { ["-\($0)"] } ?? []) + ["--\(name)"]
        case .argument, .remaining: []
        }
    }
}

public struct Flag: CommandParameter {
    public let definition: ParameterDefinition

    public init(_ name: String, short: Character? = nil, help: String) {
        definition = ParameterDefinition(name, short: short, help: help, kind: .flag)
    }
}

public struct Option<Value: Sendable>: CommandParameter {
    public let definition: ParameterDefinition

    public init(
        _ name: String,
        short: Character? = nil,
        valueName: String,
        repeatable: Bool = false,
        implicitValue: Value? = nil,
        help: String
    ) where Value: LosslessStringConvertible {
        self.init(
            name,
            short: short,
            valueName: valueName,
            repeatable: repeatable,
            implicitValue: implicitValue,
            help: help
        ) { Value($0) }
    }

    /// Return nil from the converter to reject the supplied value.
    public init(
        _ name: String,
        short: Character? = nil,
        valueName: String,
        repeatable: Bool = false,
        implicitValue: Value? = nil,
        help: String,
        transform: @escaping @Sendable (String) -> Value?
    ) {
        definition = ParameterDefinition(
            name,
            short: short,
            help: help,
            kind: .option(
                valueName: valueName,
                repeatable: repeatable,
                implicitValue: implicitValue
            ),
            convert: transform
        )
    }
}

/// An option followed by a fixed number of separate values, as in '--compare old.png new.png'.
public struct MultiValueOption: CommandParameter {
    public let definition: ParameterDefinition

    public init(_ name: String, short: Character? = nil, valueNames: [String], help: String) {
        definition = ParameterDefinition(name, short: short, help: help, kind: .values(names: valueNames))
    }
}

public struct Argument<Value: Sendable>: CommandParameter {
    public let definition: ParameterDefinition

    public init(_ name: String, required: Bool = true, help: String) where Value: LosslessStringConvertible {
        self.init(name, required: required, help: help) { Value($0) }
    }

    public init(
        _ name: String,
        required: Bool = true,
        help: String,
        transform: @escaping @Sendable (String) -> Value?
    ) {
        definition = ParameterDefinition(
            name,
            help: help,
            kind: .argument(required: required),
            convert: transform
        )
    }
}

public struct RemainingArguments: CommandParameter {
    public let definition: ParameterDefinition

    /// With passthrough enabled, after the preceding positional arguments have been supplied
    /// every remaining token is literal, including flags and subsequent '--' separators.
    public init(_ name: String, passthrough: Bool = false, help: String) {
        definition = ParameterDefinition(name, help: help, kind: .remaining(passthrough: passthrough))
    }
}

public struct ParsedArguments: Sendable {
    public internal(set) var command: Command
    public internal(set) var helpRequested = false
    var values: [ParameterDefinition: [any Sendable]] = [:]

    /// Report validation errors using the same command and usage as parsing errors.
    public func error(_ message: String) -> CommandError {
        CommandError(command: command, description: message)
    }

    public subscript(_ flag: Flag) -> Bool { values[flag.definition] != nil }
    public subscript<T>(_ argument: Argument<T>) -> T? { values[argument.definition]?.first as? T }
    public subscript(_ arguments: RemainingArguments) -> [String] {
        values[arguments.definition] as? [String] ?? []
    }

    /// For repeatable options this returns the last value. Use values(for:) for all occurrences.
    public subscript<T>(_ option: Option<T>) -> T? { values[option.definition]?.last as? T }

    /// The values in declaration order, or nil when the option is absent.
    public subscript(_ option: MultiValueOption) -> [String]? { values[option.definition] as? [String] }

    public func values<T>(for option: Option<T>) -> [T] { values[option.definition] as? [T] ?? [] }
}
