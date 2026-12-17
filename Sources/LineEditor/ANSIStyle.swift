import Darwin
import Foundation

/// Lightweight ANSI terminal styling that respects `NO_COLOR`, `TERM=dumb`, and TTY detection.
public struct ANSIStyle: Sendable {
    public var enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }

    /// Detects whether ANSI color output should be enabled for the given file descriptor.
    public static func detect(
        fileDescriptor: Int32 = STDOUT_FILENO,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ANSIStyle {
        if let noColor = environment["NO_COLOR"], !noColor.isEmpty {
            return ANSIStyle(enabled: false)
        }
        if environment["TERM"] == "dumb" {
            return ANSIStyle(enabled: false)
        }
        return ANSIStyle(enabled: isatty(fileDescriptor) == 1)
    }

    public func dim(_ text: String) -> String { wrap("2", text) }
    public func bold(_ text: String) -> String { wrap("1", text) }
    public func red(_ text: String) -> String { wrap("31", text) }
    public func green(_ text: String) -> String { wrap("32", text) }
    public func yellow(_ text: String) -> String { wrap("33", text) }
    public func blue(_ text: String) -> String { wrap("34", text) }
    public func magenta(_ text: String) -> String { wrap("35", text) }
    public func cyan(_ text: String) -> String { wrap("36", text) }
    public func gray(_ text: String) -> String { wrap("90", text) }

    private func wrap(_ code: String, _ text: String) -> String {
        guard enabled, !text.isEmpty else { return text }
        return "\u{1B}[\(code)m\(text)\u{1B}[0m"
    }

    /// Returns the visible character count of `text`, excluding CSI ANSI escape sequences.
    public static func visibleLength(of text: String) -> Int {
        var count = 0
        var iterator = text.makeIterator()
        while let ch = iterator.next() {
            if ch == "\u{1B}" {
                guard let next = iterator.next() else { break }
                if next == "[" {
                    while let param = iterator.next() {
                        if let ascii = param.asciiValue, ascii >= 0x40, ascii <= 0x7E {
                            break
                        }
                    }
                }
                continue
            }
            count += 1
        }
        return count
    }
}
