import Commands
import Foundation

struct InventoryConfiguration: Decodable {
    let workspace: String
    let repository: URL
    let families: [String: [String]]

    func validate(specs: Set<String>) throws {
        let names = families.values.flatMap { $0 }
        let unmatched = specs.symmetricDifference(names)
        let repeated = Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }.keys
        guard unmatched.isEmpty, repeated.isEmpty else {
            throw InventoryError.badGrouping(unmatched.union(repeated).sorted())
        }
    }
}

@main
enum InventoryCLI {
    private static let download = Flag("download", help: "Fetch missing, pinned Webref inputs from W3C.")
    private static let inputs = Option<String>(
        "inputs",
        valueName: "path",
        help: "Use a local Webref directory containing index.json and idlparsed/."
    )
    private static let output = Option<String>(
        "output",
        valueName: "path",
        help: "Write index.html and inventory.json here."
    )
    private static let command = Command(
        "WebAPIInventory",
        summary: "Measure Web IDL exposure in Browser from the root of this checkout.",
        parameters: [download, inputs, output]
    )

    static func main() async {
        do {
            let args = try command.parse(Array(CommandLine.arguments.dropFirst()))
            if args.helpRequested { return print(command.help) }
            let root = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
            let configuration = try JSONDecoder().decode(
                InventoryConfiguration.self,
                from: Data(contentsOf: root.appending(path: "agent/qa/web-api.json"))
            )
            let workspace = root.appending(path: configuration.workspace)
            let directory =
                args[inputs].map { URL(filePath: $0, directoryHint: .isDirectory) }
                ?? workspace.appending(path: WebrefPin.revision)
            let result =
                args[output].map { URL(filePath: $0, directoryHint: .isDirectory) }
                ?? workspace.appending(path: "report")
            try await WebrefPin.prepare(
                directory: directory,
                manifest: root.appending(path: "agent/specs/webref/api.sha256"),
                download: args[download]
            )
            let report = try await InventoryReport(
                root: root,
                directory: directory,
                revision: revision(),
                configuration: configuration
            )
            try report.write(to: result)
        } catch let error as CommandError {
            FileHandle.standardError.write(Data(error.diagnostic.utf8))
            exit(2)
        } catch {
            fail((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }

    private static func revision() -> String {
        let git = Process()
        let pipe = Pipe()
        git.executableURL = URL(filePath: "/usr/bin/git")
        git.arguments = ["rev-parse", "--verify", "HEAD"]
        git.standardOutput = pipe
        git.standardError = FileHandle.nullDevice
        do {
            try git.run()
            git.waitUntilExit()
            guard git.terminationStatus == 0, let data = try pipe.fileHandleForReading.readToEnd() else {
                return "unknown"
            }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        } catch {
            return "unknown"
        }
    }

    private static func fail(_ message: String, code: Int32 = 1) -> Never {
        FileHandle.standardError.write(Data(("WebAPIInventory: " + message + "\n").utf8))
        exit(code)
    }
}
