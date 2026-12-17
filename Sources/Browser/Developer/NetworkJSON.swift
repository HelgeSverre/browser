import Foundation
import Interface

/// Sets JSON out one member to a line, coloured by what each piece is. It reads the text and
/// nothing else. Invalid JSON gives nil.
enum NetworkJSON {
    private struct Invalid: Error {}

    private struct Printer {
        let bytes: [UInt8]
        var index = 0
        var lines = [CodeLine([])]
        /// Each open object or array contributes its expected closing delimiter.
        var closers: [UInt8] = []

        mutating func emit(_ text: String, _ tone: LogRun.Tone) {
            lines[lines.count - 1].runs.append(LogRun(text, tone))
        }

        mutating func line() {
            lines.append(CodeLine([], indentation: closers.count * 2))
        }

        mutating func skipSpace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        var next: UInt8? { index < bytes.count ? bytes[index] : nil }

        func text(from start: Int) -> String { String(decoding: bytes[start..<index], as: UTF8.self) }

        mutating func string() throws -> String {
            let start = index
            guard next == UInt8(ascii: "\"") else { throw Invalid() }
            index += 1
            while let byte = next {
                index += 1
                switch byte {
                case UInt8(ascii: "\""):
                    return text(from: start)
                case UInt8(ascii: "\\"):
                    guard let escaped = next else { throw Invalid() }
                    index += 1
                    if escaped == UInt8(ascii: "u") {
                        guard index + 4 <= bytes.count, bytes[index..<index + 4].allSatisfy(\.isHexDigit)
                        else {
                            throw Invalid()
                        }
                        index += 4
                    } else if !Array("\"\\/bfnrt".utf8).contains(escaped) {
                        throw Invalid()
                    }
                case 0..<0x20:
                    throw Invalid()
                default:
                    break
                }
            }
            throw Invalid()
        }

        mutating func digits() throws {
            let start = index
            while let byte = next, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) { index += 1 }
            if index == start { throw Invalid() }
        }

        mutating func number() throws -> String {
            let start = index
            if next == UInt8(ascii: "-") { index += 1 }
            if next == UInt8(ascii: "0") { index += 1 } else { try digits() }
            if next == UInt8(ascii: ".") {
                index += 1
                try digits()
            }
            if next == UInt8(ascii: "e") || next == UInt8(ascii: "E") {
                index += 1
                if next == UInt8(ascii: "+") || next == UInt8(ascii: "-") { index += 1 }
                try digits()
            }
            return text(from: start)
        }

        mutating func scalar(_ byte: UInt8) throws {
            switch byte {
            case UInt8(ascii: "\""): emit(try string(), .string)
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): emit(try number(), .number)
            default:
                for word in ["true", "false", "null"] where bytes[index...].starts(with: word.utf8) {
                    index += word.utf8.count
                    emit(word, .keyword)
                    return
                }
                throw Invalid()
            }
        }

        mutating func beginMember() throws {
            line()
            skipSpace()
            if closers.last == UInt8(ascii: "}") {
                emit(try string(), .keyword)
                skipSpace()
                guard next == UInt8(ascii: ":") else { throw Invalid() }
                index += 1
                emit(": ", .tertiary)
                skipSpace()
            }
        }

        mutating func printValue() throws {
            skipSpace()
            while let byte = next {
                if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                    let close = byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
                    emit(String(UnicodeScalar(byte)), .tertiary)
                    index += 1
                    skipSpace()
                    if next != close {
                        closers.append(close)
                        try beginMember()
                        continue
                    }
                    emit(String(UnicodeScalar(close)), .tertiary)
                    index += 1
                } else {
                    try scalar(byte)
                }

                // A completed value may also finish any number of enclosing containers.
                skipSpace()
                while let close = closers.last, next == close {
                    closers.removeLast()
                    line()
                    emit(String(UnicodeScalar(close)), .tertiary)
                    index += 1
                    skipSpace()
                }
                if closers.isEmpty {
                    guard next == nil else { throw Invalid() }
                    return
                }
                guard next == UInt8(ascii: ",") else { throw Invalid() }
                index += 1
                emit(",", .tertiary)
                try beginMember()
            }
            throw Invalid()
        }
    }

    static func lines(_ text: String) -> [CodeLine]? {
        var printer = Printer(bytes: Array(text.utf8))
        do {
            try printer.printValue()
            return printer.lines
        } catch {
            return nil
        }
    }
}

extension UInt8 {
    fileprivate var isHexDigit: Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(self)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(self)
    }
}
