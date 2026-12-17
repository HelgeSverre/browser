import Darwin
import Dispatch
import Foundation
import JavaScript
import JavaScriptTesting
import LineEditor
import Synchronization

/// Thread-safe `SIGINT` coordinator using `DispatchSource` so signal delivery never runs Swift
/// code inside an async signal handler context.
final class InterruptSignal: Sendable {
    static let shared = InterruptSignal()

    private let interrupted = Atomic<Bool>(false)
    private let inREPL = Atomic<Bool>(false)
    private let source: any DispatchSourceSignal

    private init() {
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(
            signal: SIGINT,
            queue: DispatchQueue.global(qos: .userInteractive)
        )
        self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if self.inREPL.load(ordering: .acquiring) {
                self.interrupted.store(true, ordering: .releasing)
            } else {
                _exit(130)
            }
        }
        source.resume()
    }

    static var isInterrupted: Bool {
        shared.interrupted.load(ordering: .acquiring)
    }

    static func install() {
        _ = shared
    }

    static func enterREPL() {
        _ = shared
        shared.interrupted.store(false, ordering: .releasing)
        shared.inREPL.store(true, ordering: .releasing)
    }

    static func leaveREPL() {
        shared.inREPL.store(false, ordering: .releasing)
        shared.interrupted.store(false, ordering: .releasing)
    }

    static func clearInterrupt() {
        shared.interrupted.store(false, ordering: .releasing)
    }
}

/// Interactive Read-Evaluate-Print Loop for `JavaScriptShell`.
struct REPL {
    var interactive: Bool
    var style: ANSIStyle
    var readPrompt: (String) -> LineEditorResult
    var recordHistory: (String) -> Void
    var write: (String) -> Void
    var diagnose: (String) -> Void
    var makeSession: () throws -> ScriptSession

    private struct AutoBinding {
        let name: String
        var lastValue: JSValue?
        var detached = false

        mutating func update(to value: JSValue, in context: JSContext) {
            guard !detached else { return }
            let global = JSValue.object(context.globalObject)
            let exists = (try? context.hasProperty(name, of: global)) ?? false
            if let lastValue {
                guard exists,
                    let current = try? context.property(name, of: global),
                    sameJSValue(current, lastValue)
                else {
                    detached = true
                    return
                }
            } else if exists {
                detached = true
                return
            }
            context.setGlobal(name, value: value)
            lastValue = value
        }

        mutating func reset() {
            lastValue = nil
            detached = false
        }
    }

    static func defaultHistoryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        if let override = environment["JS_HISTORY_FILE"] {
            return override.isEmpty ? nil : URL(filePath: expandTilde(override, environment: environment))
        }
        if let xdg = environment["XDG_STATE_HOME"], !xdg.isEmpty {
            return URL(filePath: xdg).appending(path: "browser-js/history")
        }
        if let home = environment["HOME"], !home.isEmpty {
            return URL(filePath: home).appending(path: ".local/state/browser-js/history")
        }
        return nil
    }

    static func formatValue(_ value: JSValue, style: ANSIStyle) -> String {
        switch value {
        case .undefined:
            return ""
        case .string(let text):
            return style.green(String(reflecting: text))
        case .number, .bigInt, .boolean:
            return style.yellow(value.inspectedDescription)
        case .null:
            return style.bold(value.inspectedDescription)
        case .symbol:
            return style.green(value.inspectedDescription)
        case .object:
            return value.inspectedDescription
        }
    }

    func run(initialSession: ScriptSession) throws {
        var session = initialSession
        var source = ""
        var consecutiveInterrupts = 0
        var sessionCommands: [String] = []
        var lastResult = AutoBinding(name: "_")
        var lastError = AutoBinding(name: "_error")

        InterruptSignal.enterREPL()
        defer { InterruptSignal.leaveREPL() }
        session.context.setInterruptionCheck { InterruptSignal.isInterrupted }

        while true {
            let prompt: String
            if interactive {
                prompt = source.isEmpty ? style.cyan("> ") : style.dim("... ")
            } else {
                prompt = ""
            }

            let input = readPrompt(prompt)
            switch input {
            case .eof:
                if !source.isEmpty {
                    try session.context.checkSyntax(source)
                }
                return

            case .interrupted:
                if !source.isEmpty {
                    source = ""
                    consecutiveInterrupts = 0
                    continue
                }
                consecutiveInterrupts += 1
                if consecutiveInterrupts >= 2 {
                    return
                }
                write(style.dim("(To exit, press Ctrl+C again or Ctrl+D or type .exit)\n"))
                continue

            case .line(let line):
                consecutiveInterrupts = 0
                let trimmed = line.trimmingCharacters(in: .whitespaces)

                if let action = handleDotCommand(
                    trimmed,
                    source: &source,
                    session: &session,
                    sessionCommands: &sessionCommands,
                    lastResult: &lastResult,
                    lastError: &lastError
                ) {
                    switch action {
                    case .continueLoop:
                        continue
                    case .exitREPL:
                        return
                    }
                }

                if trimmed.isEmpty && source.isEmpty {
                    continue
                }

                recordHistory(line)
                source += line + "\n"

                let completed = try evaluateBuffer(
                    source,
                    in: session,
                    lastResult: &lastResult,
                    lastError: &lastError
                )
                guard completed else { continue }

                sessionCommands.append(source.trimmingCharacters(in: .newlines))
                source = ""
            }
        }
    }

    private enum DotAction {
        case continueLoop
        case exitREPL
    }

    private func handleDotCommand(
        _ trimmed: String,
        source: inout String,
        session: inout ScriptSession,
        sessionCommands: inout [String],
        lastResult: inout AutoBinding,
        lastError: inout AutoBinding
    ) -> DotAction? {
        guard trimmed.hasPrefix(".") else { return nil }
        let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let command = String(parts[0])
        let argument = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""

        switch command {
        case ".exit":
            return .exitREPL

        case ".break":
            source = ""
            return .continueLoop

        case ".help":
            write(
                """
                .break        Discard pending multiline input
                .clear        Reset the JavaScript session
                .exit         Close the shell
                .help         Show this help message
                .load <file>  Load and evaluate a JS file in the current session
                .save <file>  Save session commands to a file
                """
                    + "\n"
            )
            return .continueLoop

        case ".clear":
            do {
                session = try makeSession()
                InterruptSignal.enterREPL()
                defer { InterruptSignal.leaveREPL() }
                session.context.setInterruptionCheck { InterruptSignal.isInterrupted }
                source = ""
                lastResult.reset()
                lastError.reset()
                write(style.dim("Session cleared.\n"))
            } catch {
                diagnose(style.red("\(error)\n"))
            }
            return .continueLoop

        case ".load":
            guard !argument.isEmpty else {
                diagnose(style.red("Usage: .load <file>\n"))
                return .continueLoop
            }
            let path = Self.expandTilde(argument)
            do {
                let text = try String(contentsOf: URL(filePath: path), encoding: .utf8)
                InterruptSignal.clearInterrupt()
                defer { InterruptSignal.clearInterrupt() }
                let value = try session.context.evaluate(text, sourceName: path)
                let formatted = Self.formatValue(value, style: style)
                if !formatted.isEmpty {
                    write(formatted + "\n")
                    lastResult.update(to: value, in: session.context)
                }
                try session.drainJobs()
                sessionCommands.append(text.trimmingCharacters(in: .newlines))
            } catch JSError.budgetExceeded where InterruptSignal.isInterrupted {
                diagnose(style.red("Interrupted\n"))
            } catch {
                lastError.update(to: Self.errorValue(from: error), in: session.context)
                diagnose(style.red("\(error)\n"))
            }
            source = ""
            return .continueLoop

        case ".save":
            guard !argument.isEmpty else {
                diagnose(style.red("Usage: .save <file>\n"))
                return .continueLoop
            }
            let path = Self.expandTilde(argument)
            do {
                let payload = sessionCommands.isEmpty ? "" : sessionCommands.joined(separator: "\n") + "\n"
                try payload.write(to: URL(filePath: path), atomically: true, encoding: .utf8)
                write(style.dim("Session saved to \(argument).\n"))
            } catch {
                diagnose(style.red("\(error)\n"))
            }
            return .continueLoop

        default:
            // Only treat as an unknown dot-command when on a fresh prompt and followed by ASCII letters
            // (so numeric literals like `.5` still evaluate as JavaScript).
            let suffix = command.dropFirst()
            if source.isEmpty, !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isLetter }) {
                diagnose(style.red("Unknown command: \(command) (type .help for commands)\n"))
                return .continueLoop
            }
            return nil
        }
    }

    /// Returns `false` if more multiline input is needed, `true` if evaluation completed or errored.
    private func evaluateBuffer(
        _ source: String,
        in session: ScriptSession,
        lastResult: inout AutoBinding,
        lastError: inout AutoBinding
    ) throws -> Bool {
        InterruptSignal.clearInterrupt()
        defer { InterruptSignal.clearInterrupt() }

        do {
            guard let value = try session.context.evaluateInput(source) else {
                return false
            }
            let formatted = Self.formatValue(value, style: style)
            if !formatted.isEmpty {
                write(formatted + "\n")
                lastResult.update(to: value, in: session.context)
            }
        } catch JSError.budgetExceeded where InterruptSignal.isInterrupted {
            diagnose(style.red("Interrupted\n"))
            return true
        } catch {
            lastError.update(to: Self.errorValue(from: error), in: session.context)
            diagnose(style.red("\(error)\n"))
            return true
        }

        do {
            try session.drainJobs()
        } catch JSError.budgetExceeded where InterruptSignal.isInterrupted {
            diagnose(style.red("Interrupted\n"))
        } catch JSError.budgetExceeded(let message) {
            throw JSError.budgetExceeded(message)
        } catch {
            lastError.update(to: Self.errorValue(from: error), in: session.context)
            diagnose(style.red("\(error)\n"))
        }
        return true
    }

    private static func errorValue(from error: any Error) -> JSValue {
        .string("\(error)")
    }

    private static func expandTilde(
        _ path: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        guard path == "~" || path.hasPrefix("~/"),
            let home = environment["HOME"], !home.isEmpty
        else {
            return path
        }
        if path == "~" { return home }
        return home + String(path.dropFirst())
    }
}

private func sameJSValue(_ lhs: JSValue, _ rhs: JSValue) -> Bool {
    switch (lhs, rhs) {
    case (.undefined, .undefined), (.null, .null):
        return true
    case (.boolean(let a), .boolean(let b)):
        return a == b
    case (.number(let a), .number(let b)):
        return a.bitPattern == b.bitPattern
    case (.bigInt(let a), .bigInt(let b)):
        return a.description == b.description
    case (.string(let a), .string(let b)):
        return a == b
    case (.object(let a), .object(let b)):
        return a === b
    case (.symbol(let a), .symbol(let b)):
        return a === b
    default:
        return false
    }
}
