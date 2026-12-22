import AppKit

/// Why a script command failed, as the script sees it.
struct ScriptFailure: Error, Equatable {
    var number: Int
    var message: String

    init(_ message: String, number: Int = errAEEventFailed) {
        self.number = number
        self.message = message
    }

    @MainActor
    func report(in command: NSScriptCommand? = .current()) {
        command?.scriptErrorNumber = number
        command?.scriptErrorString = message
    }
}

/// Cocoa delivers Apple Events and reads scripted properties on the main thread, through interfaces
/// that do not say so.
func onMainThread<Value>(_ body: @MainActor () throws -> Value) rethrows -> Value {
    nonisolated(unsafe) var value: Value?
    try MainActor.assumeIsolated { value = try body() }
    return value!
}

/// A command of the scripting dictionary. A subclass does its work in `run()`.
class ScriptCommand: NSScriptCommand {
    @MainActor
    func run() throws -> Any? { nil }

    final override func performDefaultImplementation() -> Any? {
        nonisolated(unsafe) let command = self
        return onMainThread {
            do { return try command.run() } catch {
                command.fail(error)
                return nil
            }
        }
    }

    @MainActor
    private func fail(_ error: Error) {
        let failure = error as? ScriptFailure ?? ScriptFailure(error.localizedDescription)
        failure.report(in: self)
    }

    /// Answer the script when `work` ends. The browser stays responsive in the meantime.
    ///
    /// The result is an object of the class the dictionary declares, or a descriptor where it declares
    /// `any`. Cocoa raises an exception for a descriptor in place of an object, which would end the
    /// main actor's work for good.
    @MainActor
    func finishLater(_ work: @escaping @MainActor () async throws -> Any?) {
        suspendExecution()
        Task { @MainActor in
            var result: Any?
            do { result = try await work() } catch { fail(error) }
            resumeExecution(withResult: result)
        }
    }

    /// How long the script waits for its answer, from `with timeout`. Nil when it waits forever.
    var replyTimeout: Duration? {
        let ticks = appleEvent?.attributeDescriptor(forKeyword: keyTimeoutAttr)?.int32Value ?? 0
        return ticks > 0 ? .seconds(Double(ticks) / 60) : nil
    }

    @MainActor
    var browser: Browser {
        get throws {
            guard let browser = NSApp.delegate as? Browser else {
                throw ScriptFailure("Browser is quitting.")
            }
            return browser
        }
    }

    /// What the command is told to act on: its direct parameter, or the target of the `tell` around it.
    private var target: NSScriptObjectSpecifier?

    /// Cocoa looks for a method of the receivers to do a command, and refuses the command without one.
    /// These commands do their own work, so they keep the receivers to themselves.
    override var receiversSpecifier: NSScriptObjectSpecifier? {
        get { nil }
        set { target = newValue }
    }

    /// The objects the command acts on, empty when the script names none.
    @MainActor
    func targets() throws -> [Any] {
        guard let target else { return [] }
        let found = target.objectsByEvaluatingSpecifier
        if target.evaluationErrorNumber != 0 || found == nil {
            scriptErrorOffendingObjectDescriptor = (target.evaluationError ?? target).descriptor
            throw ScriptFailure("That object does not exist.", number: errAENoSuchObject)
        }
        return found as? [Any] ?? [found].compactMap { $0 }
    }

    /// The tabs the command acts on.
    @MainActor
    func tabs() throws -> [ScriptTab] {
        let targets = try self.targets()
        let tabs = targets.compactMap { $0 as? ScriptTab }
        guard tabs.count == targets.count, !tabs.isEmpty || target != nil else {
            throw ScriptFailure("This command needs a tab.", number: errAEParamMissed)
        }
        return tabs
    }

    /// The tab an argument names, or nil when the script leaves the argument out.
    @MainActor
    func tab(in argument: String) throws -> ScriptTab? {
        guard arguments?[argument] != nil else { return nil }
        guard let tab = evaluatedArguments?[argument] as? ScriptTab else {
            throw ScriptFailure("That tab does not exist.", number: errAENoSuchObject)
        }
        return tab
    }
}
