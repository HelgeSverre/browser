import Commands
import Testing

@Suite("Commands")
struct CommandsTests {
    private let evaluate = Option<String>("eval", short: "e", valueName: "script", help: "Evaluate source.")
    private let check = Flag("check", short: "c", help: "Check syntax.")
    private let file = Argument<String>("file|-", required: false, help: "Read a file or standard input.")
    private let args = RemainingArguments("args", passthrough: true, help: "Pass arguments to the script.")

    private var shell: Command {
        Command("run", summary: "Execute a script.", parameters: [check, evaluate, file, args])
    }

    @Test("script arguments after the first operand are never parsed as options")
    func scriptArguments() throws {
        let raw = ["--help", "-c", "--", "--unknown", "-20", ""]
        let parsed = try shell.parse(["-"] + raw)
        #expect(parsed[file] == "-")
        #expect(parsed[args] == raw)
        #expect(!parsed.helpRequested)
        #expect(!parsed[check])
        #expect(try shell.parse(["--", "-script"] + raw)[file] == "-script")
        #expect(try shell.parse([])[file] == nil)
    }

    @Test("attached values preserve equals signs and separated values may begin with a dash")
    func optionValues() throws {
        #expect(try shell.parse(["--eval=x=2"])[evaluate] == "x=2")
        #expect(try shell.parse(["-ce-1"])[evaluate] == "-1")
        #expect(try shell.parse(["-e", "-1"])[evaluate] == "-1")
        #expect(try shell.parse(["-e=--help"])[evaluate] == "--help")
        #expect(try shell.parse(["--eval="])[evaluate] == "")
        #expect(try shell.parse(["-c", "--eval", "true"])[check])
    }

    @Test("subcommands can read parent flags, convert values, and gather repeated options")
    func renderingTool() throws {
        enum Format: String, Sendable { case png, jpeg }
        let verbose = Flag("verbose", short: "v", help: "Log progress.")
        let width = Argument<Int>("width", help: "Width in pixels.") { Int($0).flatMap { $0 > 0 ? $0 : nil } }
        let format = Option<Format>("format", short: "f", valueName: "type", help: "Image format.") {
            Format(rawValue: $0)
        }
        let scale = Option<Double>("scale", short: "s", valueName: "factor", repeatable: true, help: "Scale.")
        let files = RemainingArguments("files", help: "Input files.")
        let render = Command("render", summary: "Draw images.", parameters: [format, scale, width, files])
        let tool = Command("image", summary: "Image tools.", parameters: [verbose], subcommands: [render])

        let parsed = try tool.parse([
            "-v", "render", "-s2", "40", "a", "--scale=1.5", "-f", "png", "--", "-b",
        ])
        #expect(parsed.command.path == ["image", "render"])
        #expect(parsed[verbose])
        #expect(parsed[width] == 40)
        #expect(parsed[format] == .png)
        #expect(parsed[scale] == 1.5)
        #expect(parsed.values(for: scale) == [2, 1.5])
        #expect(parsed[files] == ["a", "-b"])

        let help = try tool.parse(["render", "-h"])
        #expect(help.helpRequested)
        #expect(help.command.help.contains("Usage: image render [options] <width> [files...]"))
        #expect(help.command.help.contains("-s, --scale <factor>..."))
        #expect(tool.help.contains("Draw images."))
        #expect(shell.usage == "Usage: run [options] [file|-] [args...]")

        for (tokens, reason) in [
            ([], "Missing command"),
            (["draw"], "Unknown command 'draw'"),
            (["render"], "Missing required argument <width>"),
            (["render", "0"], "Invalid value '0' for <width>"),
            (["render", "-s", "bad"], "Invalid value 'bad' for -s <factor>"),
        ] {
            expectError(tool, tokens, reason)
        }
    }

    @Test(
        "malformed options identify the spelling or missing value",
        arguments: [
            (["-x"], "Unknown option '-x'"),
            (["--unknown=value"], "Unknown option '--unknown'"),
            (["-c=false"], "Flag '-c' does not take a value"),
            (["--check="], "Flag '--check' does not take a value"),
            (["--eval"], "Option '--eval' requires <script>"),
            (["-e", "--"], "Option '-e' requires <script>"),
            (["-e", "--check"], "Option '-e' requires <script>"),
            (["-e1", "--eval=2"], "Option '--eval' may only be specified once"),
        ]
    )
    func diagnostics(_ tokens: [String], _ reason: String) {
        expectError(shell, tokens, reason)
    }

    @Test("an option with several values consumes exactly that many separate arguments")
    func multipleValues() throws {
        let range = MultiValueOption(
            "range",
            short: "r",
            valueNames: ["first", "last"],
            help: "Limit lines."
        )
        let command = Command("cut", summary: "Select lines.", parameters: [range, check, file])
        let parsed = try command.parse(["-r", "-3", "9", "notes", "-c"])
        #expect(parsed[range] == ["-3", "9"])
        #expect(parsed[file] == "notes")
        #expect(parsed[check])
        #expect(try command.parse(["notes"])[range] == nil)
        #expect(command.help.contains("-r, --range <first> <last>"))
        #expect(command.zshCompletion.contains("--range[Limit lines.]:first:_files:last:_files"))
        for (tokens, reason) in [
            (["--range", "1"], "Option '--range' requires <first> <last>"),
            (["--range", "1", "--check"], "Option '--range' requires <first> <last>"),
            (["--range=1", "2"], "Option '--range' takes <first> <last> as separate arguments"),
            (["-r", "1", "2", "-r", "3", "4"], "Option '--range' may only be specified once"),
        ] {
            expectError(command, tokens, reason)
        }
    }

    @Test("invalid declarations report ambiguous usage before parsing tokens")
    func invalidDeclarations() {
        let duplicate = Flag("copy", short: "c", help: "Copy files.")
        let required = Argument<Int>("size", help: "Number of bytes.")
        func command(_ parameters: [any CommandParameter]) -> Command {
            Command("copy", summary: "Copy data.", parameters: parameters)
        }
        expectError(command([check, duplicate]), [], "Duplicate option declaration '-c'")
        expectError(
            command([Flag("help", help: "Display help.")]),
            [],
            "Duplicate option declaration '--help'"
        )
        expectError(command([args, file]), [], "Remaining arguments must come last")
        expectError(command([file, required]), [], "Required arguments must precede optional arguments")
    }

    @Test("completion quotes help text and includes the declared options")
    func completion() {
        let output = Flag("output", short: "o", help: "User's [output]: print it.")
        let command = Command("run", summary: "Execute a script.", parameters: [output])
        #expect(command.zshCompletion.hasPrefix("#compdef run\n"))
        #expect(command.zshCompletion.contains(#"--output[User'\''s \[output\]\: print it.]"#))
        #expect(shell.zshCompletion.contains("--eval="))
    }

    @Test("options with an implicit value accept bare flags without consuming positionals")
    func implicitOptionValue() throws {
        let mode = Option<String>(
            "mode",
            valueName: "kind",
            implicitValue: "auto",
            help: "Select mode."
        )
        let target = Argument<String>("target", required: false, help: "Input target.")
        let command = Command("tool", summary: "Run tool.", parameters: [mode, target])

        let bare = try command.parse(["--mode", "file.txt"])
        #expect(bare[mode] == "auto")
        #expect(bare[target] == "file.txt")

        let explicit = try command.parse(["--mode=fast", "file.txt"])
        #expect(explicit[mode] == "fast")
        #expect(explicit[target] == "file.txt")

        #expect(command.help.contains("--mode[=<kind>]"))
        #expect(command.zshCompletion.contains("--mode=-"))
    }

    @Test("lenient parsing ignores unknown flags, macOS single-dash tokens, and malformed values")
    func lenientParsing() throws {
        let count = Option<Int>("count", valueName: "n", help: "Positive count.") {
            Int($0).flatMap { $0 > 0 ? $0 : nil }
        }
        let target = Argument<String>("target", help: "Required target.")
        let command = Command("app", summary: "Run app.", parameters: [check, count, target])

        let parsed = try command.parse(
            [
                "-psn_0_123",
                "-hardwareAccelerated",
                "--unknown",
                "--check=true",
                "--count", "1",
                "--count", "bad",
                "--count", "3",
                "--count", "not-a-number",
                "first",
                "extra",
                "--",
                "--literal",
            ],
            lenient: true
        )
        #expect(!parsed.helpRequested)
        #expect(!parsed[check])
        #expect(parsed[count] == 3)
        #expect(parsed[target] == "first")

        let trailingMissing = try command.parse(["--count", "5", "--count"], lenient: true)
        #expect(trailingMissing[count] == 5)
        #expect(trailingMissing[target] == nil)

        let beforeFlag = try command.parse(["--count", "7", "--count", "-c", "file"], lenient: true)
        #expect(beforeFlag[count] == 7)
        #expect(beforeFlag[check])
        #expect(beforeFlag[target] == "file")

        let empty = try command.parse([], lenient: true)
        #expect(empty[target] == nil)

        let duplicate = Flag("copy", short: "c", help: "Copy.")
        do {
            _ = try Command("app", summary: "Run app.", parameters: [check, duplicate]).parse(
                [],
                lenient: true
            )
            Issue.record("Expected invalid declaration error")
        } catch {
            #expect(error.description.contains("Duplicate option declaration '-c'"))
        }
    }

    @Test("CommandError diagnostic formats root and subcommand usage consistently")
    func diagnosticFormatting() {
        let sub = Command("render", summary: "Draw.", parameters: [Argument<Int>("width", help: "Width.")])
        let root = Command("image", summary: "Tools.", subcommands: [sub])

        do {
            _ = try shell.parse(["-x"])
            Issue.record("Expected unknown option error")
        } catch {
            #expect(
                error.diagnostic == """
                    run: Unknown option '-x'.
                    Usage: run [options] [file|-] [args...]
                    Try 'run --help' for options.

                    """
            )
        }

        do {
            _ = try root.parse(["render"])
            Issue.record("Expected missing argument error")
        } catch {
            #expect(
                error.diagnostic == """
                    image: Missing required argument <width>.
                    Usage: image render [options] <width>
                    Try 'image render --help' for options.

                    """
            )
        }
    }

    private func expectError(_ command: Command, _ tokens: [String], _ reason: String) {
        do {
            _ = try command.parse(tokens)
            Issue.record("Expected \(reason)")
        } catch {
            #expect(String(describing: error).contains(reason))
        }
    }
}
