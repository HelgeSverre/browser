import Foundation
import JavaScript
import JavaScriptTesting

@main
struct Shell {
    var interactive: Bool
    var nextLine: () -> String?
    var write: (String) -> Void
    var diagnose: (String) -> Void

    static func main() {
        signal(SIGINT) { _ in _exit(130) }
        let shell = Shell(
            interactive: isatty(STDIN_FILENO) == 1,
            nextLine: { readLine() },
            write: { FileHandle.standardOutput.write(Data($0.utf8)) },
            diagnose: { FileHandle.standardError.write(Data($0.utf8)) }
        )
        exit(shell.run(Array(CommandLine.arguments.dropFirst())))
    }

    func run(_ arguments: [String]) -> Int32 {
        let invocation: Invocation
        do {
            invocation = try Invocation.parse(arguments, terminal: interactive)
        } catch {
            diagnose("js: \(error)\n\(error.command.usage)\nTry 'js --help' for options.\n")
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
            case .tests(let paths, let filter):
                return try runTests(paths: paths, filter: filter)
            case .script(let source, let mode, let arguments, let repl):
                let session = ScriptSession()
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
                if repl { try readEvaluatePrint(in: session) }
            }
            return 0
        } catch let diagnostic as JSSyntaxDiagnostic {
            diagnose("\(diagnostic)\n")
            return 1
        } catch {
            let label: String
            if case .script(.file(let filename), _, _, _) = invocation {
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
        context.setHostFunction("queueMicrotask") { [weak context] values in
            guard let context else { return .undefined }
            let callback = try context.callback(from: values.first ?? .undefined)
            try context.enqueueMicrotask(callback)
            return .undefined
        }
    }

    private func readEvaluatePrint(in session: ScriptSession) throws {
        let context = session.context
        var source = ""
        while true {
            if interactive { write(source.isEmpty ? "> " : "... ") }
            guard let line = nextLine() else {
                if interactive { write("\n") }
                if !source.isEmpty { try context.checkSyntax(source) }
                return
            }
            switch line.trimmingCharacters(in: .whitespaces) {
            case ".exit": return
            case ".break":
                source = ""
                continue
            case ".help":
                write(".break  Discard pending input\n.exit   Close the shell\n")
                continue
            case "" where source.isEmpty: continue
            default: break
            }
            source += line + "\n"
            do {
                guard let value = try context.evaluateInput(source) else { continue }
                switch value {
                case .undefined: break
                default: write(value.inspectedDescription + "\n")
                }
            } catch {
                diagnose("\(error)\n")
            }
            source = ""
            do { try session.drainJobs() } catch JSError.budgetExceeded(let message) {
                throw JSError.budgetExceeded(message)
            } catch { diagnose("\(error)\n") }
        }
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
        let limit = JSExecutionLimits().maximumSourceLength
        var bytes = Data()
        while let chunk = try input.read(upToCount: min(64 * 1024, limit - bytes.count + 1)), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= limit else {
                throw JSError.budgetExceeded("source is larger than maximumSourceLength")
            }
        }
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw JSError.syntax("expected UTF-8 input")
        }
        return text
    }
}
