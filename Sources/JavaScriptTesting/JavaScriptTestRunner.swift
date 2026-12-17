import Foundation
import JavaScript

/// One fresh realm per file. Test bodies run in declaration order in that realm.
package enum JavaScriptTestRunner {
    package struct Outcome: Sendable {
        package let name: String
        package let failure: String?
    }

    private struct TestCase {
        let name: String
        let body: JSCallback
    }

    private static let harness = Result {
        guard let url = Bundle.module.url(forResource: "harness", withExtension: "js") else {
            throw JSError.host("missing JavaScript test harness")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    package static func files(in inputs: [URL]) throws -> [URL] {
        var files = Set<URL>()
        func collect(_ url: URL) throws {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values.isDirectory == true {
                let children = try FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
                for child in children { try collect(child) }
            } else if values.isRegularFile == true, url.pathExtension == "js" {
                files.insert(url.standardizedFileURL)
            }
        }
        for input in inputs { try collect(input) }
        guard !files.isEmpty else { throw JSError.host("no JavaScript test files found") }
        return files.sorted { $0.path < $1.path }
    }

    package static func run(_ source: String, sourceName: String = "<test>", filter: String? = nil) throws
        -> [Outcome]
    {
        let session = ScriptSession()
        let context = session.context
        var cases: [TestCase] = []
        var names = Set<JSString>()
        var registering = true
        context.setHostFunction("__registerTest") { [weak context] arguments in
            guard registering, let context, arguments.count == 2, case .string(let name) = arguments[0] else {
                throw JSError.host("invalid test registration")
            }
            guard names.insert(name).inserted else { throw JSError.host("duplicate test '\(name)'") }
            cases.append(TestCase(name: name.text, body: try context.callback(from: arguments[1])))
            return .undefined
        }
        try context.evaluate(harness.get())
        try context.evaluate(source, sourceName: sourceName)
        registering = false
        try session.drainJobs()
        guard !cases.isEmpty else { throw JSError.host("script registered no tests") }

        var results: [Outcome] = []
        for test in cases {
            if let filter, test.name.range(of: filter, options: .caseInsensitive) == nil { continue }
            // Drain jobs even if the body threw, so later tests never inherit pending callbacks.
            let completion = Result { try context.callback(from: context.invoke(test.body)) }
            do {
                try session.drainJobs()
                try context.invoke(completion.get())
                results.append(Outcome(name: test.name, failure: nil))
            } catch JSError.budgetExceeded(let message) {
                throw JSError.budgetExceeded("\(test.name) — \(message)")
            } catch {
                results.append(Outcome(name: test.name, failure: String(describing: error)))
            }
        }
        return results
    }
}
