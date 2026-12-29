import Commands
import JavaScript

enum Invocation {
    enum Source {
        case inline(String)
        case file(String)
        case standardInput
    }

    enum Mode { case evaluate, print, check }

    case help, version, completion
    case tests(paths: [String], filter: String?, jitMode: JSJITMode?)
    case script(Source?, mode: Mode, arguments: [String], repl: Bool, jitMode: JSJITMode?)

    private static let evaluate = Option<String>(
        "eval",
        short: "e",
        valueName: "script",
        help: "Run inline source."
    )
    private static let printValue = Option<String>(
        "print",
        short: "p",
        valueName: "expression",
        help: "Run inline source and print the result."
    )
    private static let check = Flag("check", short: "c", help: "Check syntax without running the script.")
    private static let interactive = Flag(
        "interactive",
        short: "i",
        help: "Open a REPL, optionally after a script."
    )
    private static let test = Flag("test", help: "Run JavaScript tests in files or directories.")
    private static let filter = Option<String>(
        "filter",
        valueName: "text",
        help: "With --test, select names containing this text."
    )
    private static let completions = Option<String>(
        "completions",
        valueName: "shell",
        help: "Write the zsh completion script."
    ) { $0 == "zsh" ? $0 : nil }
    private static let versionFlag = Flag("version", short: "v", help: "Show the Browser engine version.")
    private static let noJIT = Flag("no-jit", help: "Disable JavaScript JIT compilation.")
    private static let jit = Option<JSJITMode>(
        "jit",
        valueName: "mode",
        help: "JIT mode: auto, baseline, off, force, or tier2."
    ) { JSJITMode(rawValue: $0.lowercased()) }
    private static let file = Argument<String>(
        "file|-",
        required: false,
        help: "Read a UTF-8 script or stdin."
    )
    private static let arguments = RemainingArguments(
        "args",
        passthrough: true,
        help: "Pass the remaining arguments to the script as scriptArgs."
    )

    static let command = Command(
        "js",
        summary: "Run JavaScript with Browser’s Swift engine.",
        parameters: [
            evaluate, printValue, check, interactive, test, filter, noJIT, jit, completions, versionFlag,
            file, arguments,
        ],
        discussion: """
            With no source, js opens a terminal REPL or reads a script from a pipe.
            Put options before the file. Use -- before arguments to an inline script.
            Tests default to Tests/JavaScriptTests/Runtime in the current directory.

            Examples
              js -p '6 * 7'
              js -e 'print(scriptArgs[0])' -- hello
              js --check example.js
              js --test --filter Promise
            """
    )

    static func parse(_ arguments: [String], terminal: Bool) throws(CommandError) -> Invocation {
        let parsed = try command.parse(arguments)
        if parsed.helpRequested { return .help }
        if parsed[versionFlag] { return .version }
        if parsed[completions] != nil { return .completion }

        let eval = parsed[evaluate]
        let expression = parsed[printValue]
        let filename = parsed[file]
        let rest = parsed[Self.arguments]
        let operands = (filename.map { [$0] } ?? []) + rest
        let repl = parsed[interactive]
        guard !(parsed[noJIT] && parsed[jit] != nil) else {
            throw parsed.error("--no-jit cannot be combined with --jit.")
        }
        let jitMode: JSJITMode? = parsed[noJIT] ? .off : parsed[jit]
        if parsed[test] {
            guard eval == nil, expression == nil, !parsed[check], !repl else {
                throw parsed.error("--test cannot be combined with script execution options.")
            }
            return .tests(paths: operands, filter: parsed[filter], jitMode: jitMode)
        }
        guard parsed[filter] == nil else { throw parsed.error("--filter requires --test.") }
        guard eval == nil || expression == nil else { throw parsed.error("Choose either --eval or --print.") }
        guard !parsed[check] || (expression == nil && !repl) else {
            throw parsed.error("--check cannot be combined with --print or --interactive.")
        }
        let mode: Mode = parsed[check] ? .check : expression == nil ? .evaluate : .print
        if let source = eval ?? expression {
            return .script(.inline(source), mode: mode, arguments: operands, repl: repl, jitMode: jitMode)
        }
        if let filename {
            let source: Source = filename == "-" ? .standardInput : .file(filename)
            return .script(source, mode: mode, arguments: rest, repl: repl, jitMode: jitMode)
        }
        if repl || (terminal && mode != .check) {
            return .script(nil, mode: .evaluate, arguments: [], repl: true, jitMode: jitMode)
        }
        return .script(.standardInput, mode: mode, arguments: [], repl: false, jitMode: jitMode)
    }
}
