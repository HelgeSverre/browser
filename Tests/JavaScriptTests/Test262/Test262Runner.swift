import Foundation

@testable import JavaScript

enum Test262Mode: String, CaseIterable, Sendable {
    case sloppy
    case strict
}

enum Test262Outcome: Equatable, Sendable {
    case pass
    /// The test needs something the engine does not claim to support. The reason names it.
    case skip(String)
    /// The engine ran the test and produced the wrong result. The category groups similar failures.
    case fail(category: String, detail: String)
}

/// Runs Test262 test files against the interpreter by the rules of Test262's INTERPRETING.md.
/// One corpus worker owns each runner and its prepared includes.
final class Test262Runner {
    private enum HarnessInclude {
        case source(String)
        case program(JSProgramNode)
    }

    /// Features from Test262's `features.txt` that the engine implements. A test that names any other
    /// feature is skipped and reported, never counted as a pass.
    static let supportedFeatures: Set<String> = [
        "let", "const", "explicit-resource-management", "arrow-function", "template", "optional-chaining",
        "coalesce-expression",
        "logical-assignment-operators", "exponentiation", "numeric-separator-literal", "BigInt",
        "optional-catch-binding", "globalThis", "computed-property-names", "json-superset",
        "json-parse-with-source",
        "string-trimming", "Object.is", "Array.prototype.includes", "String.prototype.includes",
        "String.prototype.endsWith", "String.prototype.trimStart", "String.prototype.trimEnd",
        "String.prototype.at", "String.fromCodePoint", "Symbol", "Symbol.toPrimitive", "Symbol.hasInstance",
        "Symbol.toStringTag", "Symbol.prototype.description", "Symbol.asyncIterator", "Symbol.match",
        "Symbol.matchAll", "Symbol.replace", "Symbol.search", "Symbol.split", "Symbol.species",
        "Symbol.isConcatSpreadable",
        "Symbol.iterator", "destructuring-binding", "destructuring-assignment", "default-parameters",
        "rest-parameters", "object-rest", "object-spread", "class", "new.target", "super", "Reflect",
        "Reflect.construct", "ArrayBuffer", "Map", "Set", "set-methods", "WeakMap", "WeakSet",
        "WeakRef", "FinalizationRegistry",
        "symbols-as-weakmap-keys",
        "class-fields-public", "class-fields-private", "class-methods-private",
        "class-static-fields-public", "class-static-fields-private", "class-static-methods-private",
        "class-static-block", "class-fields-private-in", "hashbang",
        "error-cause", "Error.isError", "top-level-await", "Promise", "async-functions", "async-iteration",
        "generators",
        "Promise.allSettled", "Promise.any", "Promise.prototype.finally", "promise-with-resolvers",
        "u180e",
        "regexp-named-groups", "regexp-lookbehind", "regexp-dotall", "regexp-match-indices",
        "regexp-duplicate-named-groups", "regexp-modifiers", "regexp-v-flag",
        "regexp-unicode-property-escapes", "cross-realm",
        "String.prototype.matchAll",
        "String.prototype.replaceAll",
        "Proxy", "proxy-missing-checks", "Reflect.setPrototypeOf",
        "change-array-by-copy", "Object.hasOwn", "array-find-from-last", "Object.fromEntries",
        "__getter__", "__setter__", "Array.prototype.flat", "Array.prototype.flatMap", "array-grouping",
        "Array.prototype.at", "Array.prototype.values", "stable-array-sort", "Reflect.set",
        "Reflect.setPrototypeOf", "for-in-order", "Symbol.unscopables", "__proto__",
        "String.prototype.isWellFormed", "String.prototype.toWellFormed", "RegExp.escape",
        "Math.sumPrecise", "AggregateError", "well-formed-json-stringify",
        "Array.fromAsync", "upsert",
        "align-detached-buffer-semantics-with-web-reality",
        "TypedArray.prototype.at", "stable-typedarray-sort",
        "DataView.prototype.setUint8", "DataView.prototype.getInt8",
        "DataView.prototype.getInt16", "DataView.prototype.getInt32",
        "DataView.prototype.getUint16", "DataView.prototype.getUint32",
        "DataView.prototype.getFloat32", "DataView.prototype.getFloat64",
        "TypedArray", "DataView", "Int8Array", "Int16Array", "Int32Array", "Uint8Array", "Uint16Array",
        "Uint32Array", "Uint8ClampedArray", "Float16Array", "Float32Array", "Float64Array",
        "arraybuffer-transfer", "resizable-arraybuffer", "iterator-helpers", "iterator-sequencing",
        "joint-iteration", "promise-try", "uint8array-base64", "legacy-regexp", "for-of", "Temporal",
        "Intl.Era-monthcode",
    ]

    /// Flags that require host behaviour the engine does not have: shared-memory agents.
    static let unsupportedFlags: Set<String> = ["CanBlockIsFalse", "CanBlockIsTrue"]

    /// Bound runaway tests independently of page execution. Exhaustion is a failure.
    static let limits = JSExecutionLimits(
        maximumSteps: 1_000_000,
        maximumQueuedJobs: 1_024,
        maximumJobsPerCheckpoint: 256
    )
    /// Test262's asynchronous completion protocol has no event-loop timeout. Bound a scenario by
    /// the same number of jobs that one realm may retain, while allowing several normal checkpoints.
    static let maximumAsyncJobs = limits.maximumQueuedJobs

    let harnessDirectory: URL
    /// The root containing the pinned `test` tree. Module requests never escape this directory.
    let testDirectory: URL?
    private var harnessIncludes: [String: HarnessInclude] = [:]

    init(harnessDirectory: URL, testDirectory: URL? = nil) {
        self.harnessDirectory = harnessDirectory
        self.testDirectory = testDirectory
    }

    /// The modes a test runs in. `onlyStrict`, `noStrict` and `raw` restrict it to one.
    static func modes(for metadata: Test262Metadata) -> [Test262Mode] {
        if metadata.flags.contains("module") { return [.strict] }
        if metadata.flags.contains("onlyStrict") { return [.strict] }
        if metadata.flags.contains("noStrict") || metadata.flags.contains("raw") { return [.sloppy] }
        return Test262Mode.allCases
    }

    private func harnessProgram(named name: String, in interpreter: JSInterpreter) throws -> JSProgramNode? {
        switch harnessIncludes[name] {
        case .source(let source): return try interpreter.parse(source)
        case .program(let program): return program
        case nil: break
        }
        let file = harnessDirectory.appending(path: name)
        guard let source = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let program = try interpreter.parse(source)
        // Tagged templates store a realm object on their syntax node. Reparse any source with a backtick.
        harnessIncludes[name] = source.utf8.contains(0x60) ? .source(source) : .program(program)
        return program
    }

    func run(
        source: String,
        metadata: Test262Metadata,
        mode: Test262Mode,
        path: String? = nil
    ) -> Test262Outcome {
        if let flag = metadata.flags.sorted().first(where: Test262Runner.unsupportedFlags.contains) {
            return .skip("flag: \(flag)")
        }
        let module = metadata.flags.contains("module")
        if let feature = metadata.features.first(where: {
            !Test262Runner.supportedFeatures.contains($0)
                && !(module && ["dynamic-import", "import-attributes", "json-modules"].contains($0))
        }) {
            return .skip("feature: \(feature)")
        }

        let context = JSContext(limits: Test262Runner.limits)
        let interpreter = context.interpreter
        let realms = Test262RealmGroup()
        let rootRealm = realms.register(context)
        defer { realms.releaseAll() }
        let completion = metadata.flags.contains("async") ? Test262Completion() : nil
        interpreter.installTest262Host(completion: completion, realm: rootRealm)

        if !metadata.flags.contains("raw") {
            for name in ["assert.js", "sta.js"] + metadata.includes {
                do {
                    guard let program = try harnessProgram(named: name, in: interpreter) else {
                        return .skip("include: \(name)")
                    }
                    _ = try interpreter.run(program)
                } catch {
                    return .fail(
                        category: "harness",
                        detail: "\(name): \(describe(error, interpreter).detail)"
                    )
                }
            }
        }

        if metadata.flags.contains("module") {
            return runModule(
                source: source,
                metadata: metadata,
                path: path,
                completion: completion,
                context: context,
                interpreter: interpreter
            )
        }

        let program: JSProgramNode
        switch Self.parse(source: source, metadata: metadata, mode: mode, interpreter: interpreter) {
        case .parsed(let node): program = node
        case .finished(let outcome): return outcome
        }
        if let negative = metadata.negative, negative.phase == "resolution" {
            return .skip("negative phase: resolution")
        }

        do {
            _ = try interpreter.run(program)
        } catch {
            let thrown = describe(error, interpreter)
            if thrown.isLimit { return .fail(category: "limit", detail: thrown.detail) }
            if let negative = metadata.negative {
                return thrown.type == negative.type
                    ? .pass
                    : .fail(
                        category: "wrong-error",
                        detail: "expected \(negative.type), got \(thrown.detail)"
                    )
            }
            let category = thrown.type == "Test262Error" ? "assertion" : "exception: \(thrown.type)"
            return .fail(category: category, detail: thrown.detail)
        }
        if let negative = metadata.negative {
            return .fail(category: "missing-runtime-error", detail: "expected \(negative.type) to be thrown")
        }
        if let completion {
            return drainJobs(context: context, interpreter: interpreter)
                ?? asyncOutcome(completion, interpreter: interpreter)
        }
        return .pass
    }

    enum ParseResult {
        case parsed(JSProgramNode)
        case finished(Test262Outcome)
    }

    /// Check only the entry source. Test262 groups syntax and early errors under the parse phase.
    static func parse(
        source: String,
        metadata: Test262Metadata,
        mode: Test262Mode,
        interpreter: JSInterpreter
    ) -> ParseResult {
        let module = metadata.flags.contains("module")
        // INTERPRETING.md prepends a directive for strict scripts. Modules are already strict.
        let text = mode == .strict && !module ? "\"use strict\";\n" + source : source
        let negative = metadata.negative.flatMap { $0.phase == "parse" ? $0 : nil }
        do {
            let program = try interpreter.parse(text, goal: module ? .module : .script)
            if let negative {
                return .finished(
                    .fail(category: "missing-early-error", detail: "expected \(negative.type) while parsing")
                )
            }
            return .parsed(program)
        } catch let failure as JSSyntaxFailure {
            if failure.unsupported {
                return .finished(.fail(category: "unsupported-syntax", detail: failure.message))
            }
            guard let negative else {
                return .finished(.fail(category: "syntax-error", detail: failure.message))
            }
            return .finished(
                negative.type == "SyntaxError"
                    ? .pass
                    : .fail(category: "wrong-error", detail: "expected \(negative.type), got SyntaxError")
            )
        } catch {
            return .finished(.fail(category: "limit", detail: String(describing: error)))
        }
    }

    private func runModule(
        source: String,
        metadata: Test262Metadata,
        path: String?,
        completion: Test262Completion?,
        context: JSContext,
        interpreter: JSInterpreter
    ) -> Test262Outcome {
        guard let testDirectory, let path else { return .skip("module: test path unavailable") }
        let root = testDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let entry: String
        do {
            entry = try moduleIdentity(path, from: nil, root: root)
        } catch {
            return failure(for: error, interpreter: interpreter)
        }

        var records: [JSModuleKey: JSModuleRecord] = [:]
        func parse(_ text: String, identity: String) throws -> JSModuleRecord {
            let importMeta = JSObject()
            importMeta["url"] = .string(identity)
            return try context.parseModule(text, sourceName: identity, importMeta: importMeta)
        }
        func readSource(for identity: String) throws -> String {
            guard let text = try? String(contentsOf: root.appending(path: identity), encoding: .utf8) else {
                throw JSError.syntax("module request cannot be resolved")
            }
            return text
        }
        func resolve(_ request: JSModuleRequest, from importer: String) throws -> JSModuleKey {
            let type = try request.moduleType()
            let path = try moduleIdentity(request.specifier.text, from: importer, root: root)
            // Local fixtures use the extension in place of a response MIME type.
            guard path.lowercased().hasSuffix(".json") == (type == .json) else {
                throw JSError.type("module type does not match fixture")
            }
            return JSModuleKey(path, type: type)
        }
        func load(_ identity: JSModuleKey) throws {
            var pending = [identity]
            while let next = pending.popLast() {
                guard records[next] == nil else { continue }
                let text = try readSource(for: next.identity)
                let record =
                    try next.type == .json
                    ? context.parseJSONModule(text) : parse(text, identity: next.identity)
                records[next] = record
                for request in record.requestedModules.reversed() {
                    pending.append(try resolve(request, from: next.identity))
                }
            }
        }

        // Defer imports until the current module traversal unwinds. Every import
        // shares the entry's root-confined resolver and evaluated module records.
        context.setDynamicImportHandler { request in
            guard case .module(let importer?) = request.referrer else {
                throw JSError.type("missing module referrer")
            }
            let promise = try context.makePromise()
            try context.enqueueMicrotask {
                do {
                    let target = try resolve(request.request, from: importer)
                    try load(target)
                    let graph = try context.makeModuleGraph(records: records) { importer, request in
                        try resolve(request, from: importer)
                    }
                    try graph.evaluate(target, resolving: promise)
                } catch let error as JSSyntaxDiagnostic {
                    try context.reject(promise, because: JSError.syntax(error.message))
                } catch {
                    try context.reject(promise, because: error)
                }
            }
            return promise.value
        }

        func outcome(for error: Error, phase: String) -> Test262Outcome {
            if let diagnostic = error as? JSSyntaxDiagnostic, diagnostic.unsupported {
                return .fail(category: "unsupported-syntax", detail: diagnostic.message)
            }
            let thrown = describe(error, interpreter)
            if thrown.isLimit { return .fail(category: "limit", detail: thrown.detail) }
            guard let negative = metadata.negative else {
                let category = thrown.type == "Test262Error" ? "assertion" : "exception: \(thrown.type)"
                return .fail(category: category, detail: thrown.detail)
            }
            guard negative.phase == phase else {
                return .fail(
                    category: "wrong-phase",
                    detail: "expected \(negative.phase), got \(phase): \(thrown.detail)"
                )
            }
            guard thrown.type == negative.type else {
                return .fail(
                    category: "wrong-error",
                    detail: "expected \(negative.type), got \(thrown.detail)"
                )
            }
            return .pass
        }

        let entryRecord: JSModuleRecord
        do {
            entryRecord = try parse(source, identity: entry)
        } catch {
            return outcome(for: error, phase: "parse")
        }
        if let negative = metadata.negative, negative.phase == "parse" {
            return .fail(category: "missing-early-error", detail: "expected \(negative.type) while parsing")
        }
        records[JSModuleKey(entry)] = entryRecord

        let graph: JSModuleGraph
        do {
            for request in entryRecord.requestedModules {
                try load(resolve(request, from: entry))
            }
            graph = try context.makeModuleGraph(records: records) { importer, request in
                try resolve(request, from: importer)
            }
            try graph.link(entry)
        } catch {
            return outcome(for: error, phase: "resolution")
        }
        if let negative = metadata.negative, negative.phase == "resolution" {
            return .fail(
                category: "missing-resolution-error",
                detail: "expected \(negative.type) during linking"
            )
        }
        do {
            try graph.evaluate(entry)
        } catch {
            return outcome(for: error, phase: "runtime")
        }
        if let evaluation = entryRecord.evaluationPromise {
            if let failure = drainJobs(context: context, interpreter: interpreter) { return failure }
            switch evaluation.state {
            case .pending: return .fail(category: "async-incomplete", detail: "module evaluation is pending")
            case .rejected: return outcome(for: JSThrow(value: evaluation.result), phase: "runtime")
            case .fulfilled: break
            }
        } else if completion != nil, let failure = drainJobs(context: context, interpreter: interpreter) {
            return failure
        }
        if let negative = metadata.negative {
            return .fail(
                category: "missing-runtime-error",
                detail: "expected \(negative.type) during evaluation"
            )
        }
        return completion.map { asyncOutcome($0, interpreter: interpreter) } ?? .pass
    }

    private func moduleIdentity(_ request: String, from importer: String?, root: URL) throws -> String {
        guard !request.hasPrefix("/") else { throw JSError.syntax("module request escapes the test tree") }
        let directory: URL
        if let importer {
            directory = root.appending(path: importer).deletingLastPathComponent()
            guard request.hasPrefix("./") || request.hasPrefix("../") else {
                throw JSError.syntax("module request is not relative")
            }
        } else {
            directory = root
        }
        let candidate = directory.appending(path: request).standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.path
        guard candidate.path.hasPrefix(rootPath + "/") else {
            throw JSError.syntax("module request escapes the test tree")
        }
        return String(candidate.path.dropFirst(rootPath.count + 1))
    }

    /// Delivers microtasks until the async harness finishes and the queue is quiet. A completed
    /// test is not accepted before this catches a second `$DONE` or a later uncaught callback error.
    private func drainJobs(context: JSContext, interpreter: JSInterpreter) -> Test262Outcome? {
        var jobsRun = 0
        while true {
            let checkpoint: JSJobCheckpoint
            do {
                checkpoint = try context.performMicrotaskCheckpoint()
            } catch {
                return failure(for: error, interpreter: interpreter)
            }
            jobsRun += checkpoint.jobsRun

            if let error = checkpoint.uncaughtErrors.first {
                return failure(for: error, interpreter: interpreter)
            }
            if jobsRun >= Test262Runner.maximumAsyncJobs && checkpoint.pendingJobs > 0 {
                return .fail(
                    category: "async-liveness",
                    detail: "completion did not quiesce within \(Test262Runner.maximumAsyncJobs) jobs"
                )
            }
            if checkpoint.pendingJobs == 0 { return nil }
        }
    }

    private func asyncOutcome(_ completion: Test262Completion, interpreter: JSInterpreter) -> Test262Outcome {
        switch completion.result {
        case .success:
            return .pass
        case .failure(let value):
            return .fail(category: "async-failure", detail: describe(value, interpreter))
        case .duplicate:
            return .fail(category: "async-duplicate-completion", detail: "$DONE called more than once")
        case .pending:
            return .fail(category: "async-incomplete", detail: "$DONE was not called")
        }
    }

    private func failure(for error: Error, interpreter: JSInterpreter) -> Test262Outcome {
        let thrown = describe(error, interpreter)
        if thrown.isLimit { return .fail(category: "limit", detail: thrown.detail) }
        return .fail(category: "async-exception: \(thrown.type)", detail: thrown.detail)
    }

    private struct Thrown {
        var type: String
        var detail: String
        var isLimit = false
    }

    /// Names the constructor of an uncaught exception, as the negative `type` check requires.
    private func describe(_ error: Error, _ interpreter: JSInterpreter) -> Thrown {
        let limitMarkers = ["is too deep", "maximumCallDepth reached"]
        if let diagnostic = error as? JSSyntaxDiagnostic {
            return Thrown(type: "SyntaxError", detail: diagnostic.description)
        }
        if let failure = error as? JSSyntaxFailure {
            return Thrown(type: "SyntaxError", detail: "SyntaxError: \(failure.message)")
        }
        if let engineError = error as? JSError {
            let detail = engineError.description
            switch engineError {
            case .syntax: return Thrown(type: "SyntaxError", detail: detail)
            case .reference: return Thrown(type: "ReferenceError", detail: detail)
            case .type: return Thrown(type: "TypeError", detail: detail)
            case .range(let message):
                return Thrown(
                    type: "RangeError",
                    detail: detail,
                    isLimit: limitMarkers.contains(where: message.contains)
                )
            case .budgetExceeded: return Thrown(type: "budget", detail: detail, isLimit: true)
            case .host: return Thrown(type: "HostError", detail: detail)
            }
        }
        guard let thrown = error as? JSThrow else {
            return Thrown(type: "unknown", detail: String(describing: error))
        }
        guard case .object(let object) = thrown.value else {
            return Thrown(type: "primitive", detail: "threw \(thrown.value.description)")
        }
        var type = "object"
        if case .object(let constructor)? = try? interpreter.get(object, "constructor"),
            case .string(let name)? = try? interpreter.get(constructor, "name")
        {
            type = name.text
        }
        var message = ""
        if case .string(let text)? = try? interpreter.get(object, "message") { message = text.text }
        let isLimit = type == "RangeError" && limitMarkers.contains(where: message.contains)
        return Thrown(type: type, detail: "\(type): \(message)", isLimit: isLimit)
    }

    private func describe(_ value: JSValue, _ interpreter: JSInterpreter) -> String {
        guard case .object(let object) = value else { return "threw \(value.description)" }
        var type = "object"
        if case .object(let constructor)? = try? interpreter.get(object, "constructor"),
            case .string(let name)? = try? interpreter.get(constructor, "name")
        {
            type = name.text
        }
        var message = ""
        if case .string(let text)? = try? interpreter.get(object, "message") { message = text.text }
        return "\(type): \(message)"
    }
}
