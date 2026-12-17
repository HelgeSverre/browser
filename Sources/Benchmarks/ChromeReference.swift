import Foundation

struct ChromeReference: Codable, Sendable {
    let version: String
    let results: [Result]

    struct Result: Codable, Sendable {
        let name: String
        let batchSize: Int
        let nanoseconds: [Double]
    }

    static func run(_ scripts: [ScriptWorkload], samples: Int, warmups: Int) throws -> ChromeReference {
        guard let chrome = Bundle(path: "/Applications/Google Chrome.app"),
            let executable = chrome.executableURL,
            FileManager.default.isExecutableFile(atPath: executable.path),
            let version = chrome.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            !version.isEmpty
        else { throw BenchmarkError.unavailable("Google Chrome is required in /Applications for --chrome.") }

        let html = document(scripts, samples: samples, warmups: warmups)
        let body = try dumpBody(html, using: executable)
        guard let results = try? JSONDecoder().decode([Result].self, from: Data(body.utf8)),
            results.count == scripts.count
        else { throw BenchmarkError.invalidResult("Unexpected Chrome output: \(body)") }
        for (result, script) in zip(results, scripts) {
            guard result.name == script.name, result.batchSize > 0,
                result.batchSize.nonzeroBitCount == 1, result.nanoseconds.count == samples,
                result.nanoseconds.allSatisfy({ $0.isFinite && $0 > 0 })
            else { throw BenchmarkError.invalidResult("Invalid Chrome samples for \(script.name).") }
        }
        return ChromeReference(version: version, results: results)
    }

    private static func dumpBody(_ html: String, using executable: URL) throws
        -> Substring
    {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("Benchmarks-\(UUID())")
        try files.createDirectory(
            at: folder,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? files.removeItem(at: folder) }
        let input = folder.appendingPathComponent("measure.html")
        let output = folder.appendingPathComponent("output.html")
        try html.write(to: input, atomically: false, encoding: .utf8)
        // A file keeps large sample sets from blocking Chrome on a full stdout pipe.
        try Data().write(to: output)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--headless=new", "--dump-dom", "--user-data-dir=\(folder.path)/profile",
            "--no-first-run", "--no-default-browser-check", "--use-mock-keychain",
            "--disable-background-networking", "--disable-component-update", "--disable-sync",
            "--disable-extensions", "--host-resolver-rules=MAP * ~NOTFOUND", input.absoluteString,
        ]
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw BenchmarkError.invalidResult("Chrome exited with status \(process.terminationStatus).")
        }
        let dump = try String(contentsOf: output, encoding: .utf8)
        guard let start = dump.range(of: "<body>")?.upperBound,
            let end = dump[start...].range(of: "</body>")?.lowerBound
        else { throw BenchmarkError.invalidResult("Chrome returned no document body.") }
        return dump[start..<end]
    }

    private static func document(_ scripts: [ScriptWorkload], samples: Int, warmups: Int) -> String {
        let tasks = scripts.map { #"measure("\#($0.name)", \#($0.source), \#($0.expected))"# }
        return """
            <!doctype html><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'">
            <body><script>
            function measure(name, call, expected) {
                let batchSize = 1;
                const values = [];
                function batch() {
                    const start = performance.now();
                    for (let i = 0; i < batchSize; i++) values[i] = call();
                    const elapsed = performance.now() - start;
                    for (let i = 0; i < batchSize; i++) {
                        if (values[i] !== expected) throw Error(name + " checksum mismatch");
                    }
                    return elapsed;
                }
                // Require two long enough batches to avoid calibrating against a single slow call.
                while (batch() < 8 || batch() < 8) batchSize *= 2;
                for (let i = 0; i < \(warmups); i++) batch();
                const nanoseconds = Array.from({length: \(samples)}, () => batch() * 1e6 / batchSize);
                return {name, batchSize, nanoseconds};
            }
            try {
                document.body.textContent = JSON.stringify([\(tasks.joined(separator: ",\n"))]);
            } catch (error) {
                document.body.textContent = String(error);
            }
            </script>
            """
    }
}
