import Foundation
import JavaScript
import JavaScriptTesting
import LineEditor

@main
struct Shell {
    var interactive: Bool
    var style: ANSIStyle
    var readPrompt: (String) -> LineEditorResult
    var recordHistory: (String) -> Void
    var write: (String) -> Void
    var diagnose: (String) -> Void

    init(
        interactive: Bool,
        style: ANSIStyle = ANSIStyle(enabled: false),
        readPrompt: @escaping (String) -> LineEditorResult,
        recordHistory: @escaping (String) -> Void = { _ in },
        write: @escaping (String) -> Void,
        diagnose: @escaping (String) -> Void
    ) {
        self.interactive = interactive
        self.style = style
        self.readPrompt = readPrompt
        self.recordHistory = recordHistory
        self.write = write
        self.diagnose = diagnose
    }

    init(
        interactive: Bool,
        style: ANSIStyle = ANSIStyle(enabled: false),
        nextLine: @escaping () -> String?,
        write: @escaping (String) -> Void,
        diagnose: @escaping (String) -> Void
    ) {
        self.interactive = interactive
        self.style = style
        self.readPrompt = { prompt in
            if interactive, !prompt.isEmpty { write(prompt) }
            guard let line = nextLine() else {
                if interactive { write("\n") }
                return .eof
            }
            return .line(line)
        }
        self.recordHistory = { _ in }
        self.write = write
        self.diagnose = diagnose
    }

    static func main() {
        InterruptSignal.install()
        let interactive = isatty(STDIN_FILENO) == 1
        let style = ANSIStyle.detect(fileDescriptor: STDOUT_FILENO)
        let write: (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) }
        let diagnose: (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }

        let shell: Shell
        if interactive {
            let editor = LineEditor(
                terminal: POSIXTerminal(),
                historyFileURL: REPL.defaultHistoryURL()
            )
            shell = Shell(
                interactive: true,
                style: style,
                readPrompt: { editor.readLine(prompt: $0) },
                recordHistory: { editor.recordHistory($0) },
                write: write,
                diagnose: diagnose
            )
        } else {
            shell = Shell(
                interactive: false,
                style: style,
                nextLine: { readLine() },
                write: write,
                diagnose: diagnose
            )
        }
        exit(shell.run(Array(CommandLine.arguments.dropFirst())))
    }

    func run(_ arguments: [String]) -> Int32 {
        let invocation: Invocation
        do {
            invocation = try Invocation.parse(arguments, terminal: interactive)
        } catch {
            diagnose(error.diagnostic)
            return 2
        }
        do {
            switch invocation {
            case .help:
                write(Invocation.command.help + "\n")
            case .version:
                guard let url = Bundle.module.url(forResource: "VERSION", withExtension: nil) else {
                    throw JSError.host("missing VERSION resource")
                }
                let version = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                write("Browser JavaScript \(version)\n")
            case .completion:
                write(Invocation.command.zshCompletion)
            case .tests(let paths, let filter, let jitMode):
                if let jitMode { JSJITMode.setDefault(jitMode) }
                defer { if jitMode != nil { JSJITMode.setDefault(nil) } }
                return try runTests(paths: paths, filter: filter)
            case .script(let source, let mode, let arguments, let repl, let jitMode):
                let limits = jitMode.map { JSExecutionLimits(jitMode: $0) } ?? JSExecutionLimits()
                let session = ScriptSession(limits: limits)
                let context = session.context
                if mode != .check {
                    try installGlobals(in: context, arguments: arguments)
                }
                if let source {
                    let text = try source.read()
                    if mode == .check {
                        try context.checkSyntax(text, sourceName: source.name)
                    } else {
                        let value = try context.evaluate(text, sourceName: source.name)
                        if mode == .print { write(value.inspectedDescription + "\n") }
                        try session.drainJobs()
                    }
                }
                if repl { try readEvaluatePrint(in: session, arguments: arguments, limits: limits) }
            }
            return 0
        } catch let diagnostic as JSSyntaxDiagnostic {
            diagnose("\(diagnostic)\n")
            return 1
        } catch {
            let label: String
            if case .script(.file(let filename), _, _, _, _) = invocation {
                label = filename
            } else {
                label = "js"
            }
            diagnose("\(label): \(error)\n")
            return 1
        }
    }

    private func installGlobals(in context: JSContext, arguments: [String]) throws {
        context.setGlobal("scriptArgs", value: try context.makeArray(arguments.map(JSValue.string)))
        func printer(to sink: @escaping (String) -> Void) -> ([JSValue]) -> JSValue {
            { values in
                sink(values.map(\.inspectedDescription).joined(separator: " ") + "\n")
                return .undefined
            }
        }
        let printLine = printer(to: write)
        let printError = printer(to: diagnose)
        context.setHostFunction("print", body: printLine)
        let console = JSObject()
        console.defineHostFunction("log", body: printLine)
        console.defineHostFunction("info", body: printLine)
        console.defineHostFunction("error", body: printError)
        console.defineHostFunction("warn", body: printError)
        context.setGlobal("console", value: .object(console))
        let clock = ContinuousClock()
        let start = clock.now
        let performance = JSObject()
        performance.defineHostFunction("now") { _ in
            .number((clock.now - start) / .milliseconds(1))
        }
        context.setGlobal("performance", value: .object(performance))
        context.setHostFunction("queueMicrotask") { [weak context] values in
            guard let context else { return .undefined }
            let callback = try context.callback(from: values.first ?? .undefined)
            try context.enqueueMicrotask(callback)
            return .undefined
        }
    }

    private func readEvaluatePrint(
        in session: ScriptSession,
        arguments: [String],
        limits: JSExecutionLimits
    ) throws {
        let repl = REPL(
            interactive: interactive,
            style: style,
            readPrompt: readPrompt,
            recordHistory: recordHistory,
            write: write,
            diagnose: diagnose,
            makeSession: {
                let fresh = ScriptSession(limits: limits)
                try installGlobals(in: fresh.context, arguments: arguments)
                return fresh
            }
        )
        try repl.run(initialSession: session)
    }

    private func runTests(paths: [String], filter: String?) throws -> Int32 {
        let inputs = paths.isEmpty ? ["Tests/JavaScriptTests/Runtime"] : paths
        let files = try JavaScriptTestRunner.files(in: inputs.map { URL(filePath: $0) })
        var passed = 0
        var failed = 0
        let directory = FileManager.default.currentDirectoryPath + "/"
        for file in files {
            let path = file.path(percentEncoded: false)
            let label = path.hasPrefix(directory) ? String(path.dropFirst(directory.count)) : path
            do {
                let results = try JavaScriptTestRunner.run(
                    String(contentsOf: file, encoding: .utf8),
                    sourceName: label,
                    filter: filter
                )
                guard !results.isEmpty else { continue }
                write("\(label)\n")
                for result in results {
                    if let error = result.failure {
                        failed += 1
                        diagnose("FAIL \(label) / \(result.name)\n  \(error)\n")
                    } else {
                        passed += 1
                        write("  PASS \(result.name)\n")
                    }
                }
            } catch let diagnostic as JSSyntaxDiagnostic {
                failed += 1
                diagnose("FAIL \(diagnostic)\n")
            } catch {
                failed += 1
                diagnose("FAIL \(label)\n  \(error)\n")
            }
        }
        guard passed + failed > 0 else { throw JSError.host("no tests matched the filter") }
        write("\(passed) passed, \(failed) failed\n")
        return failed == 0 ? 0 : 1
    }
}

extension Invocation.Source {
    fileprivate var name: String {
        switch self {
        case .inline: "<eval>"
        case .file(let path): path
        case .standardInput: "<stdin>"
        }
    }

    fileprivate func read() throws -> String {
        let input: FileHandle
        switch self {
        case .inline(let source): return source
        case .file(let path): input = try FileHandle(forReadingFrom: URL(filePath: path))
        case .standardInput: input = .standardInput
        }
        defer { if case .file = self { try? input.close() } }
        let bytes = try input.readToEnd() ?? Data()
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw JSError.syntax("expected UTF-8 input")
        }
        return text
    }
}
