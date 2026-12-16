import Foundation
import Testing

@testable import SpecGen

@Suite("SpecGen options")
struct SpecGenTests {
    private func run(_ arguments: String...) -> (status: Int32, output: String, errors: String) {
        var output = ""
        var errors = ""
        let status = SpecGen.run(arguments, write: { output += $0 }, diagnose: { errors += $0 })
        return (status, output, errors)
    }

    @Test("Generation is the default and the search starts in the current directory")
    func options() throws {
        let defaults = try #require(try Options.parse([]))
        #expect(!defaults.checkOnly)
        #expect(defaults.repositoryRoot.path == FileManager.default.currentDirectoryPath)

        let checked = try #require(try Options.parse(["--repository-root=/tmp/example", "--check"]))
        #expect(checked.checkOnly)
        #expect(checked.repositoryRoot.path == "/tmp/example")
        #expect(try Options.parse(["-h"]) == nil)
    }

    @Test("Help succeeds, while invalid arguments and a missing package return status 1")
    func exitStatus() {
        let help = run("--help")
        #expect(help.status == 0)
        #expect(help.output.contains("Usage: SpecGen [options]"))
        #expect(help.output.contains("--repository-root <path>"))
        #expect(help.errors.isEmpty)

        for (arguments, reason) in [
            (["--verify"], "Unknown option '--verify'"),
            (["--repository-root"], "Option '--repository-root' requires <path>"),
            (["extra"], "Unexpected argument 'extra'"),
        ] {
            var errors = ""
            #expect(SpecGen.run(arguments, write: { _ in }, diagnose: { errors += $0 }) == 1)
            #expect(errors.contains(reason))
            #expect(errors.contains("Usage: SpecGen"))
        }

        let outside = run("--check", "--repository-root", "/")
        #expect(outside.status == 1)
        #expect(outside.errors == "SpecGen error: could not locate Package.swift above /\n")
    }
}
