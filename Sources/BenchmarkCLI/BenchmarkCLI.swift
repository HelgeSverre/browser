import Benchmarks
import Commands
import Foundation

@main
enum BenchmarkCLI {
    static func main() async {
        do {
            try await Runner.run(Array(CommandLine.arguments.dropFirst()))
        } catch let error as CommandError {
            FileHandle.standardError.write(Data(error.diagnostic.utf8))
            exit(2)
        } catch {
            diagnose("\(error)")
            exit(1)
        }
    }

    private static func diagnose(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}
