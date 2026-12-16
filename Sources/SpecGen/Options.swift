import Commands
import Foundation

struct Options {
    let checkOnly: Bool
    let repositoryRoot: URL

    private static let check = Flag(
        "check",
        help: "Verify the pinned inputs and generated files without writing."
    )
    private static let root = Option<String>(
        "repository-root",
        valueName: "path",
        help: "Start the search for Package.swift here. Defaults to the current directory."
    )

    static let command = Command(
        "SpecGen",
        summary: "Generate Swift sources from the pinned standards snapshots.",
        parameters: [check, root]
    )

    /// Returns nil when help was requested.
    static func parse(_ arguments: [String]) throws(CommandError) -> Options? {
        let parsed = try command.parse(arguments)
        if parsed.helpRequested { return nil }
        return Options(
            checkOnly: parsed[check],
            repositoryRoot: URL(fileURLWithPath: parsed[root] ?? FileManager.default.currentDirectoryPath)
        )
    }
}
