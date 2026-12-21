/// A command takes positional arguments or dispatches to subcommands. Each command
/// consumes its own options, as in 'tool -v build -j4'. Help is available as -h or --help.
public struct Command: Sendable {
    public let name: String
    public let summary: String
    public let discussion: String
    public let subcommands: [Command]
    public private(set) var path: [String]
    let options: [ParameterDefinition]
    let positionals: [ParameterDefinition]
    static let helpFlag = Flag("help", short: "h", help: "Show this help.")

    public init(
        _ name: String,
        summary: String,
        parameters: [any CommandParameter] = [],
        subcommands: [Command] = [],
        discussion: String = ""
    ) {
        self.name = name
        self.summary = summary
        self.discussion = discussion
        self.subcommands = subcommands
        path = [name]
        let definitions = parameters.map(\.definition)
        positionals = definitions.filter { $0.spellings.isEmpty }
        options = definitions.filter { !$0.spellings.isEmpty } + [Self.helpFlag.definition]
    }

    func selecting(_ subcommand: Command) -> Command {
        var selected = subcommand
        selected.path = path + [subcommand.name]
        return selected
    }

    /// Parse tokens excluding the executable name. A standalone '--' ends option parsing.
    /// Use '--name=value' or '-nvalue' when a value would itself be recognized as an option.
    /// When `lenient` is true, unknown options, malformed values, and missing or extra
    /// arguments are ignored instead of throwing `CommandError`. Invalid declarations still throw.
    public func parse(_ arguments: [String], lenient: Bool = false) throws(CommandError) -> ParsedArguments {
        var parser = Parser(command: self, arguments: arguments, lenient: lenient)
        try parser.parse(self)
        return parser.result
    }

    public var usage: String {
        var parts = path + ["[options]"]
        if !subcommands.isEmpty { parts.append("<command>") }
        for argument in positionals {
            switch argument.kind {
            case .argument(let required): parts.append(required ? "<\(argument.name)>" : "[\(argument.name)]")
            case .remaining: parts.append("[\(argument.name)...]")
            default: break
            }
        }
        return "Usage: " + parts.joined(separator: " ")
    }

    public var help: String {
        var sections = [usage, summary]
        func append(_ title: String, _ rows: [(String, String)]) {
            guard let width = rows.map({ $0.0.count }).max() else { return }
            let lines = rows.map { label, text in
                "  \(label)" + String(repeating: " ", count: width + 2 - label.count) + text
            }
            sections.append(([title] + lines).joined(separator: "\n"))
        }
        append("Commands:", subcommands.map { ($0.name, $0.summary) })
        append("Arguments:", positionals.map { ($0.name, $0.help) })
        let optionRows = options.map { option in
            var label = option.spellings.joined(separator: ", ")
            switch option.kind {
            case .option(let valueName, let repeatable, let implicitValue):
                label +=
                    (implicitValue != nil ? "[=<\(valueName)>]" : " <\(valueName)>")
                    + (repeatable ? "..." : "")
            case .values(let names): label += names.map { " <\($0)>" }.joined()
            default: break
            }
            return (label, option.help)
        }
        append("Options:", optionRows)
        if !discussion.isEmpty { sections.append(discussion) }
        return sections.joined(separator: "\n\n")
    }
}
