import Foundation

/// Read the pinned Git objects directly, including in a sparse WPT checkout.
@main
enum IndexWPT {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            throw WPTIndex.InvalidInput.snapshot("Expected WPT checkout and Webref index.json")
        }
        let revision = WPTIndex.revision
        func git(_ arguments: String...) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", CommandLine.arguments[1]] + arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw WPTIndex.InvalidInput.snapshot(arguments.joined(separator: " "))
            }
            return String(decoding: data, as: UTF8.self)
        }

        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let specs = try JSONDecoder().decode(WPTIndex.Webref.self, from: data).results
        let paths = Set(specs.filter { $0.idl != nil }.flatMap(\.directories))
        let directories = try git("ls-tree", "-rdz", "--name-only", revision).split(separator: "\0").map(
            String.init
        )
        var rows = ["revision\t" + revision]
        rows += paths.intersection(directories).sorted().map { "directory\t" + $0 }

        let files = try git("ls-tree", "-rz", "--name-only", revision).split(separator: "\0")
        for file in files {
            if file.hasPrefix("interfaces/"), file.hasSuffix(".idl") {
                rows.append("interface\t" + file)
            }
            guard !file.hasPrefix("tools/"), !file.hasPrefix("resources/"),
                file.hasSuffix(".js") || file.hasSuffix(".html"),
                file.split(separator: "/").last?.contains("idlharness") == true
            else { continue }
            let source = try git("cat-file", "blob", revision + ":" + file)
            // At this pin calls have a literal array of spec names, using single or double quotes.
            // Keep unsupported forms visible for review without executing any test scripts.
            let calls = source.components(separatedBy: "idl_test(")
            guard calls.count == 2, let end = calls[1].firstIndex(of: "]"),
                let names = try? JSONDecoder().decode(
                    [String].self,
                    from: Data(calls[1][...end].replacingOccurrences(of: "'", with: "\"").utf8)
                ), !names.isEmpty
            else {
                rows.append("unresolved\t" + file)
                continue
            }
            rows.append("harness\t" + file + "\t" + names.joined(separator: "\t"))
        }
        print(rows.joined(separator: "\n"))
    }
}
