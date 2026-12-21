public struct CommandError: Error, CustomStringConvertible {
    public let command: Command
    public let description: String

    public var diagnostic: String {
        let invocation = command.path.joined(separator: " ")
        let program = command.path.first ?? command.name
        return "\(program): \(description)\n\(command.usage)\nTry '\(invocation) --help' for options.\n"
    }
}

struct Parser {
    var result: ParsedArguments
    private var tokens: ArraySlice<String>
    private let lenient: Bool
    private var literal = false
    private var options: [String: ParameterDefinition] = [:]

    init(command: Command, arguments: [String], lenient: Bool = false) {
        result = ParsedArguments(command: command)
        tokens = arguments[...]
        self.lenient = lenient
    }

    private mutating func prepare(_ command: Command) throws(CommandError) {
        result.command = command
        options.removeAll()
        for option in command.options {
            guard !option.name.isEmpty, option.name.first != "-",
                !option.name.contains(where: { $0.isWhitespace || $0 == "=" }),
                option.short != "-", option.short != "=", option.short?.isWhitespace != true
            else {
                throw result.error(
                    "Invalid option declaration '\(option.name)'. Use names without leading dashes."
                )
            }
            for spelling in option.spellings {
                guard options.updateValue(option, forKey: spelling) == nil else {
                    throw result.error("Duplicate option declaration '\(spelling)'.")
                }
            }
        }
        if !command.subcommands.isEmpty && !command.positionals.isEmpty {
            throw result.error("A command with subcommands cannot declare positional arguments.")
        }
        if Set(command.subcommands.map(\.name)).count != command.subcommands.count {
            throw result.error("Subcommand names must be unique.")
        }
        var optional = false
        for (index, parameter) in command.positionals.enumerated() {
            switch parameter.kind {
            case .argument(let required):
                if optional && required {
                    throw result.error("Required arguments must precede optional arguments.")
                }
                optional = !required
            case .remaining where index != command.positionals.count - 1:
                throw result.error("Remaining arguments must come last.")
            default: break
            }
        }
    }

    mutating func parse(_ command: Command) throws(CommandError) {
        try prepare(command)
        var positionals = command.positionals[...]
        while let token = tokens.popFirst() {
            if !literal && token == "--" {
                literal = true
                continue
            }
            if !literal && token.hasPrefix("-") && token != "-" {
                try parseOptions(token)
                if !lenient && result.helpRequested { return }
                continue
            }
            if !command.subcommands.isEmpty {
                guard let child = command.subcommands.first(where: { $0.name == token }) else {
                    if lenient { continue }
                    let names = command.subcommands.map(\.name).joined(separator: ", ")
                    throw result.error("Unknown command '\(token)'. Choose \(names).")
                }
                return try parse(command.selecting(child))
            }
            guard let parameter = positionals.first else {
                if lenient { continue }
                throw result.error("Unexpected argument '\(token)'.")
            }
            try store(token, for: parameter, label: "<\(parameter.name)>")
            if case .argument = parameter.kind { positionals.removeFirst() }
            if let rest = positionals.first, case .remaining(passthrough: true) = rest.kind {
                literal = true
            }
        }
        if !lenient && !command.subcommands.isEmpty {
            throw result.error("Missing command. See '\(command.path.joined(separator: " ")) --help'.")
        }
        if !lenient, let missing = positionals.first, case .argument(required: true) = missing.kind {
            throw result.error("Missing required argument <\(missing.name)>.")
        }
    }

    private mutating func store(_ text: String, for parameter: ParameterDefinition, label: String)
        throws(CommandError)
    {
        guard let value = parameter.convert(text) else {
            if lenient { return }
            throw result.error("Invalid value '\(text)' for \(label).")
        }
        result.values[parameter, default: []].append(value)
    }

    private mutating func parseOptions(_ token: String) throws(CommandError) {
        let long = token.hasPrefix("--")
        var suffix = token.dropFirst(long ? 2 : 1)
        if lenient && !long {
            var scan = suffix
            while let character = scan.first {
                guard let option = options["-\(character)"] else { return }
                scan = scan.dropFirst()
                switch option.kind {
                case .flag:
                    if scan.first == "=" { return }
                case .option, .values:
                    scan = scan[scan.endIndex...]
                default:
                    break
                }
            }
        }
        repeat {
            let name = long ? suffix.prefix { $0 != "=" } : suffix.prefix(1)
            suffix = suffix.dropFirst(name.count)
            let spelling = (long ? "--" : "-") + name
            guard let option = options[spelling] else {
                if lenient { return }
                throw result.error("Unknown option '\(spelling)'.")
            }
            switch option.kind {
            case .flag:
                guard suffix.first != "=" else {
                    if lenient { return }
                    throw result.error("Flag '\(spelling)' does not take a value.")
                }
                if option == Command.helpFlag.definition {
                    result.helpRequested = true
                    return
                }
                result.values[option] = [true]
            case .option(let valueName, let repeatable, let implicitValue):
                if !lenient && !repeatable && result.values[option] != nil {
                    throw result.error("Option '--\(option.name)' may only be specified once.")
                }
                if suffix.isEmpty, let implicitValue {
                    result.values[option, default: []].append(implicitValue)
                    return
                }
                let value: String
                if !suffix.isEmpty {
                    value = String(suffix.first == "=" ? suffix.dropFirst() : suffix)
                } else if lenient {
                    guard let next = tokens.first, !next.isEmpty, !next.hasPrefix("-") else { return }
                    value = tokens.removeFirst()
                } else {
                    guard let next = tokens.first, next != "--", options[next] == nil else {
                        throw result.error("Option '\(spelling)' requires <\(valueName)>.")
                    }
                    value = tokens.removeFirst()
                }
                return try store(value, for: option, label: "\(spelling) <\(valueName)>")
            case .values(let names):
                guard !names.isEmpty else {
                    throw result.error("Option '--\(option.name)' must declare at least one value.")
                }
                if !lenient && result.values[option] != nil {
                    throw result.error("Option '--\(option.name)' may only be specified once.")
                }
                let label = names.map { "<\($0)>" }.joined(separator: " ")
                guard suffix.isEmpty else {
                    if lenient { return }
                    throw result.error("Option '\(spelling)' takes \(label) as separate arguments.")
                }
                if lenient {
                    var collected: [String] = []
                    for _ in names {
                        guard let next = tokens.first, !next.isEmpty, !next.hasPrefix("-") else { return }
                        collected.append(tokens.removeFirst())
                    }
                    for text in collected {
                        try store(text, for: option, label: "\(spelling) \(label)")
                    }
                    return
                }
                for _ in names {
                    guard let next = tokens.first, next != "--", options[next] == nil else {
                        throw result.error("Option '\(spelling)' requires \(label).")
                    }
                    try store(tokens.removeFirst(), for: option, label: "\(spelling) \(label)")
                }
                return
            default: break
            }
        } while !suffix.isEmpty
    }
}
