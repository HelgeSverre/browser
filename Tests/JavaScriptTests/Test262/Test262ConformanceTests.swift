import Foundation
import Testing

@testable import JavaScript

@Suite("Pinned Test262 corpus")
struct Test262ConformanceTests {
    private let corpus = Test262Corpus.pinned

    /// Runs every pinned test in each of its modes. `TEST262_FILTER` restricts the run to paths that
    /// contain its value and prints each outcome.
    private func runCorpus(filter: String?) async throws -> [Test262Corpus.Result] {
        let environment = ProcessInfo.processInfo.environment
        let moduleOnly = environment["TEST262_MODULES"] != nil
        let candidates = try moduleOnly ? corpus.moduleTestPaths() : corpus.testPaths()
        let paths = candidates.filter {
            filter == nil || filter?.isEmpty == true || $0.contains(filter ?? "")
        }
        guard !paths.isEmpty else { return [] }
        let corpus = corpus
        let workerCount = min(paths.count, ProcessInfo.processInfo.activeProcessorCount)
        var results = [Test262Corpus.Result]()
        try await withThrowingTaskGroup(of: [Test262Corpus.Result].self) { workers in
            for worker in 0..<workerCount {
                workers.addTask {
                    try await Test262Corpus.onDocumentStack {
                        let runner = Test262Runner(
                            harnessDirectory: corpus.harnessDirectory,
                            testDirectory: corpus.testDirectory
                        )
                        var batch = [Test262Corpus.Result]()
                        for index in stride(from: worker, to: paths.count, by: workerCount) {
                            batch.append(contentsOf: try corpus.run(paths[index], using: runner))
                        }
                        return batch
                    }
                }
            }
            for try await batch in workers { results.append(contentsOf: batch) }
        }
        return results.sorted {
            ($0.scenario.path, $0.scenario.mode.rawValue) < ($1.scenario.path, $1.scenario.mode.rawValue)
        }
    }

    @Test("every scenario passes, is skipped for a stated reason, or is a recorded failure")
    func corpusMatchesRecordedExpectations() async throws {
        let environment = ProcessInfo.processInfo.environment
        let filter = environment["TEST262_FILTER"]
        let results = try await runCorpus(filter: filter)
        #expect(!results.isEmpty)

        if filter != nil || environment["TEST262_MODULES"] != nil {
            for result in results {
                print("\(result.scenario.path) [\(result.scenario.mode.rawValue)] \(result.outcome)")
            }
            print("Test262 diagnostic selection: expectations and status are not checked")
            return
        }
        if environment["TEST262_RECORD"] != nil {
            try Test262Corpus.expectations(for: results).write(
                to: corpus.expectationsFile,
                atomically: true,
                encoding: .utf8
            )
            try Test262Corpus.status(for: results).write(
                to: corpus.statusFile,
                atomically: true,
                encoding: .utf8
            )
            return
        }

        let expected = try corpus.expectedFailures()
        var reported = 0
        func report(_ message: String) {
            reported += 1
            if reported <= 40 { Issue.record(Comment(rawValue: message)) }
        }
        var failing: Set<Test262Corpus.Scenario> = []
        for result in results {
            let name = "\(result.scenario.path) [\(result.scenario.mode.rawValue)]"
            guard case .fail(let category, let detail) = result.outcome else { continue }
            failing.insert(result.scenario)
            guard let recorded = expected[result.scenario] else {
                report("regression: \(name) fails with \(category): \(detail)")
                continue
            }
            if recorded != category {
                report("\(name) changed from \(recorded) to \(category): \(detail)")
            }
        }
        for scenario in expected.keys.sorted(by: { ($0.path, $0.mode.rawValue) < ($1.path, $1.mode.rawValue) }
        )
        where !failing.contains(scenario) {
            report("\(scenario.path) [\(scenario.mode.rawValue)] no longer fails. Record the improvement.")
        }
        if reported > 40 { Issue.record("\(reported - 40) further differences are not shown") }

        let status = try String(contentsOf: corpus.statusFile, encoding: .utf8)
        #expect(status == Test262Corpus.status(for: results), "STATUS.md is out of date")
    }

    @Test("pinned files match their recorded SHA-256 digests")
    func corpusIsUnmodified() throws {
        #expect(try corpus.checksumMismatches() == [])
    }

    @Test("front matter yields flags, includes, features and the negative expectation")
    func metadataParsing() {
        let metadata = Test262Metadata(
            source: """
                // Copyright
                /*---
                description: >
                    phase: not a key
                    - not an item
                esid: sec-example
                flags: [onlyStrict, async]
                includes:
                  - compareArray.js
                  - propertyHelper.js
                features: [let, "Symbol.iterator"]
                negative:
                  phase: parse
                  type: SyntaxError
                ---*/
                $DONOTEVALUATE();
                """
        )
        #expect(metadata.flags == ["onlyStrict", "async"])
        #expect(metadata.includes == ["compareArray.js", "propertyHelper.js"])
        #expect(metadata.features == ["let", "Symbol.iterator"])
        #expect(metadata.negative == Test262Metadata.Negative(phase: "parse", type: "SyntaxError"))
        #expect(Test262Metadata(source: "var x;") == Test262Metadata())
    }

    @Test("flags select the modes a test runs in")
    func modeSelection() {
        func modes(_ flags: String) -> [Test262Mode] {
            Test262Runner.modes(for: Test262Metadata(source: "/*---\nflags: [\(flags)]\n---*/"))
        }
        #expect(modes("") == [.sloppy, .strict])
        #expect(modes("onlyStrict") == [.strict])
        #expect(modes("noStrict") == [.sloppy])
        #expect(modes("raw") == [.sloppy])
        #expect(modes("module") == [.strict])
    }

    @Test("outcomes follow the negative phase, error type, mode and feature rules")
    func outcomes() {
        let runner = Test262Runner(harnessDirectory: corpus.harnessDirectory)
        func outcome(_ frontMatter: String, _ body: String, _ mode: Test262Mode = .sloppy) -> Test262Outcome {
            let source = "/*---\n\(frontMatter)\n---*/\n\(body)"
            return runner.run(source: source, metadata: Test262Metadata(source: source), mode: mode)
        }
        func category(_ outcome: Test262Outcome) -> String? {
            if case .fail(let category, _) = outcome { return category }
            return nil
        }
        let parseError = "negative:\n  phase: parse\n  type: SyntaxError"
        let runtimeError = "negative:\n  phase: runtime\n  type: ReferenceError"

        #expect(outcome("", "assert.sameValue(1 + 1, 2);") == .pass)
        #expect(category(outcome("", "assert.sameValue(1 + 1, 3);")) == "assertion")
        #expect(category(outcome("", "null.x;")) == "exception: TypeError")
        #expect(category(outcome("", "var = 1;")) == "syntax-error")

        // A parse-phase negative test passes only when nothing ran and the parser rejected the source.
        #expect(outcome(parseError, "$DONOTEVALUATE(); var = 1;") == .pass)
        #expect(category(outcome(parseError, "var x = 1;")) == "missing-early-error")
        #expect(category(outcome(parseError, #"/\p{Extended_Pictographic}/u;"#)) == "missing-early-error")
        #expect(category(outcome(parseError, "throw new SyntaxError();")) == "missing-early-error")

        #expect(outcome(runtimeError, "missing;") == .pass)
        #expect(category(outcome(runtimeError, "null.x;")) == "wrong-error")
        #expect(category(outcome(runtimeError, "var x;")) == "missing-runtime-error")

        // The same source differs by mode: sloppy code creates a global, strict code throws.
        #expect(outcome("", "undeclared = 1;", .sloppy) == .pass)
        #expect(category(outcome("", "undeclared = 1;", .strict)) == "exception: ReferenceError")
        #expect(outcome(parseError, "with ({}) {}", .strict) == .pass)

        #expect(outcome("features: [Atomics]", "Atomics;") == .skip("feature: Atomics"))
        #expect(outcome("flags: [module]", "export default 1;") == .skip("module: test path unavailable"))
        #expect(outcome("includes: [missing.js]", "") == .skip("include: missing.js"))
        #expect(outcome("includes: [compareArray.js]", "assert.compareArray([1, 2], [1, 2]);") == .pass)
        #expect(category(outcome("flags: [raw]", "assert(true);")) == "exception: ReferenceError")
        #expect(category(outcome("", "while (true) {}")) == "limit")
    }

    @Test("includes run in order and create objects in each scenario’s realm")
    func harnessIncludesUseFreshRealms() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let includes = [
            "assert.js": "let order = 'assert';",
            "sta.js": "order += ' sta';",
            "ordinary.js": "order += ' ordinary'; function ownArray() { return []; }",
            "template.js": "order += ' template'; const strings = (parts => parts)`test`;",
        ]
        for (name, source) in includes {
            try source.write(to: directory.appending(path: name), atomically: true, encoding: .utf8)
        }

        let runner = Test262Runner(harnessDirectory: directory)
        let source = """
            /*---
            includes: [ordinary.js, template.js]
            ---*/
            if (order !== 'assert sta ordinary template') throw new Error('include order');
            if (Object.getPrototypeOf(ownArray()) !== Array.prototype) throw new Error('function realm');
            if (Object.getPrototypeOf(strings) !== Array.prototype) throw new Error('template realm');
            if ('changed' in Array.prototype) throw new Error('prior scenario');
            Array.prototype.changed = true;
            """
        let metadata = Test262Metadata(source: source)
        for mode in Test262Mode.allCases {
            #expect(runner.run(source: source, metadata: metadata, mode: mode) == .pass)
        }
    }

    @Test("module scenarios use strict parsing and root-confined graph resolution")
    func moduleScenarios() throws {
        let runner = Test262Runner(
            harnessDirectory: corpus.harnessDirectory,
            testDirectory: corpus.testDirectory
        )
        func outcome(_ path: String) throws -> Test262Outcome {
            let file = corpus.testDirectory.appending(path: path)
            let source = try String(contentsOf: file, encoding: .utf8)
            return runner.run(
                source: source,
                metadata: Test262Metadata(source: source),
                mode: .strict,
                path: path
            )
        }
        func category(_ outcome: Test262Outcome) -> String? {
            if case .fail(let category, _) = outcome { return category }
            return nil
        }

        #expect(try outcome("language/comments/hashbang/module.js") == .pass)
        #expect(try outcome("language/reserved-words/await-module.js") == .pass)
        #expect(
            try outcome("built-ins/Proxy/preventExtensions/trap-is-undefined-target-is-proxy.js") == .pass
        )

        func negative(_ phase: String, _ source: String) -> Test262Outcome {
            var metadata = Test262Metadata()
            metadata.flags = ["module"]
            metadata.negative = .init(phase: phase, type: "SyntaxError")
            return runner.run(source: source, metadata: metadata, mode: .strict, path: "entry.js")
        }

        let missingExport = "import { missing } from './entry.js';"
        #expect(negative("resolution", missingExport) == .pass)
        #expect(category(negative("runtime", missingExport)) == "wrong-phase")
        #expect(category(negative("resolution", "throw new SyntaxError();")) == "missing-resolution-error")
        #expect(negative("runtime", "throw new SyntaxError();") == .pass)
        #expect(negative("runtime", "await Promise.reject(new SyntaxError());") == .pass)

        func asynchronous(_ body: String) -> Test262Outcome {
            var metadata = Test262Metadata()
            metadata.flags = ["module", "async"]
            return runner.run(source: body, metadata: metadata, mode: .strict, path: "entry.js")
        }
        #expect(asynchronous("await 0; $DONE();") == .pass)
        #expect(asynchronous("await import('./language/comments/hashbang/module.js'); $DONE();") == .pass)
        #expect(category(asynchronous("$DONE(); await new Promise(() => {});")) == "async-incomplete")
        #expect(category(asynchronous("$DONE(); await 0; $DONE();")) == "async-duplicate-completion")
        #expect(category(asynchronous("$DONE(); await 0; throw new TypeError();")) == "exception: TypeError")

        let escaping = "/*---\nflags: [module]\n---*/\nimport '../../../harness/assert.js';"
        #expect(
            category(
                runner.run(
                    source: escaping,
                    metadata: Test262Metadata(source: escaping),
                    mode: .strict,
                    path: "language/comments/hashbang/module.js"
                )
            ) == "exception: SyntaxError"
        )
    }

    @Test("Module fixtures share JSON exports and require a matching import type")
    func jsonModuleFixtures() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "[4]".write(to: directory.appending(path: "value.json"), atomically: true, encoding: .utf8)
        let runner = Test262Runner(harnessDirectory: corpus.harnessDirectory, testDirectory: directory)
        let source = """
            /*---
            flags: [module]
            features: [import-attributes, json-modules, dynamic-import]
            ---*/
            import value from './value.json' with { type: 'json' };
            const ns = await import('./value.json', { with: { type: 'json' } });
            assert.sameValue(ns.default, value);
            assert.sameValue(value[0], 4);
            assert.sameValue(await import('./value.json').catch(e => e.name), 'TypeError');
            """
        #expect(
            runner.run(
                source: source,
                metadata: Test262Metadata(source: source),
                mode: .strict,
                path: "entry.js"
            ) == .pass
        )
    }

    @Test("async scenarios require one successful completion after draining Promise jobs")
    func asyncCompletion() {
        let runner = Test262Runner(harnessDirectory: corpus.harnessDirectory)
        func outcome(_ body: String) -> Test262Outcome {
            let source = "/*---\nflags: [async]\n---*/\n\(body)"
            return runner.run(source: source, metadata: Test262Metadata(source: source), mode: .sloppy)
        }
        func category(_ outcome: Test262Outcome) -> String? {
            if case .fail(let category, _) = outcome { return category }
            return nil
        }

        #expect(
            outcome("Promise.resolve(3).then(value => { assert.sameValue(value, 3); $DONE(); });") == .pass
        )
        #expect(
            category(outcome("Promise.reject(new TypeError('rejected')).then($DONE, $DONE);"))
                == "async-failure"
        )
        #expect(category(outcome("$DONE(); $DONE();")) == "async-duplicate-completion")
        #expect(category(outcome("Promise.resolve();")) == "async-incomplete")
        let repeating = "function again() { Promise.resolve().then(again); } again();"
        #expect(category(outcome(repeating)) == "async-liveness")
    }
}
