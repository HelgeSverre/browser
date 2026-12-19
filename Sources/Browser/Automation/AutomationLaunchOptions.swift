import CoreGraphics
import Foundation

/// Parsed launch flags controlling headless execution and the localhost automation server.
struct AutomationLaunchOptions: Sendable, Equatable {
    var remoteDebuggingPort: UInt16?
    var remoteDebuggingAddress: String = "127.0.0.1"
    var headless: Bool = false
    var windowSize: CGSize?
    var initialAddress: String?

    /// Flags that accept a separate space-delimited argument token when not using `=`.
    private static let valueTakingFlags: Set<String> = [
        "--remote-debugging-port",
        "--remote-debugging-address",
        "--user-data-dir",
        "--profile",
        "--appearance",
        "--window-size",
        "--window-position",
        "--proxy-server",
        "--proxy-bypass-list",
        "--lang",
        "--user-agent",
        "--force-device-scale-factor",
    ]

    /// Parses process launch arguments (skipping `argv[0]`).
    static func parse(_ arguments: [String]) -> AutomationLaunchOptions {
        var options = AutomationLaunchOptions()
        let args = Array(arguments.dropFirst())
        var index = 0
        var endOfOptions = false

        while index < args.count {
            let arg = args[index]
            index += 1

            guard !arg.isEmpty else { continue }

            if endOfOptions {
                if options.initialAddress == nil {
                    options.initialAddress = arg
                }
                continue
            }

            if arg == "--" {
                endOfOptions = true
                continue
            }

            if arg.hasPrefix("-") {
                parseFlag(arg, args: args, index: &index, into: &options)
                continue
            }

            if options.initialAddress == nil {
                options.initialAddress = arg
            }
        }

        return options
    }

    static func isLoopbackAddress(_ raw: String) -> Bool {
        normalizedLoopbackAddress(raw) != nil
    }

    private static func normalizedLoopbackAddress(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count >= 2 {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        switch trimmed {
        case "127.0.0.1", "localhost", "::1":
            return trimmed
        default:
            return nil
        }
    }

    private static func parseFlag(
        _ arg: String,
        args: [String],
        index: inout Int,
        into options: inout AutomationLaunchOptions
    ) {
        let name: String
        let inlineValue: String?
        if let equalsIndex = arg.firstIndex(of: "=") {
            name = String(arg[..<equalsIndex])
            inlineValue = String(arg[arg.index(after: equalsIndex)...])
        } else {
            name = arg
            inlineValue = nil
        }

        switch name {
        case "--remote-debugging-port":
            let value = inlineValue ?? consumeValue(from: args, index: &index)
            if let value, let port = parsePort(value) {
                options.remoteDebuggingPort = port
            } else {
                options.remoteDebuggingPort = nil
            }

        case "--remote-debugging-address":
            let value = inlineValue ?? consumeValue(from: args, index: &index)
            if let value, let loopback = normalizedLoopbackAddress(value) {
                options.remoteDebuggingAddress = loopback
            }

        case "--headless":
            if let inlineValue {
                switch inlineValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "", "new", "old", "true", "1":
                    options.headless = true
                case "false", "0":
                    options.headless = false
                default:
                    options.headless = true
                }
            } else {
                options.headless = true
            }

        case "--window-size":
            let value = inlineValue ?? consumeValue(from: args, index: &index)
            if let value, let size = parseWindowSize(value) {
                options.windowSize = size
            }

        default:
            if inlineValue == nil, valueTakingFlags.contains(name) {
                _ = consumeValue(from: args, index: &index)
            }
        }
    }

    private static func consumeValue(from args: [String], index: inout Int) -> String? {
        guard index < args.count else { return nil }
        let next = args[index]
        guard !next.isEmpty, !next.hasPrefix("-") else { return nil }
        index += 1
        return next
    }

    private static func parsePort(_ raw: String) -> UInt16? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII) else { return nil }
        return UInt16(trimmed)
    }

    private static func parseWindowSize(_ raw: String) -> CGSize? {
        let separators = CharacterSet(charactersIn: ",xX")
        let parts = raw.components(separatedBy: separators)
        guard parts.count == 2,
            let width = Double(parts[0].trimmingCharacters(in: .whitespaces)),
            let height = Double(parts[1].trimmingCharacters(in: .whitespaces)),
            width > 0, height > 0
        else { return nil }
        return CGSize(width: width, height: height)
    }
}
