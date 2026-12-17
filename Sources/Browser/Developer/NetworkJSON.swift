import Foundation
import Interface

/// Sets JSON out one member to a line, coloured by what each piece is. It reads the text and
/// nothing else: no value is ever built from it. A text that is not JSON, is too long or is nested
/// too deep gives nil; one that would take too many lines is read to its end and cut after them.
enum NetworkJSON {
    static let deepest = 64
    static let mostLines = NetworkDetail.mostLines
    static let largest = NetworkDetail.largestBody

    private struct Invalid: Error {}

    private struct Printer {
        let bytes: [UInt8]
        var index = 0
        var lines: [[LogRun]] = [[]]
        /// The spaces the next piece on a new line starts with.
        var indent = ""
        /// How many lines were left out after the last one kept.
        var hidden = 0

        mutating func emit(_ text: String, _ tone: LogRun.Tone) {
            guard hidden == 0 else { return }
            lines[lines.count - 1].append(LogRun(indent + text, tone))
            indent = ""
        }

        mutating func line(depth: Int) {
            guard hidden == 0, lines.count < NetworkJSON.mostLines else {
                hidden += 1
                return
            }
            lines.append([])
            indent = String(repeating: "  ", count: depth)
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

        mutating func value(depth: Int) throws {
            skipSpace()
            guard let byte = next else { throw Invalid() }
            switch byte {
            case UInt8(ascii: "{"): try members(depth: depth, close: UInt8(ascii: "}"), named: true)
            case UInt8(ascii: "["): try members(depth: depth, close: UInt8(ascii: "]"), named: false)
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

        /// The members of an object or the elements of an array, each on a line of its own.
        mutating func members(depth: Int, close: UInt8, named: Bool) throws {
            guard depth < NetworkJSON.deepest else { throw Invalid() }
            emit(String(UnicodeScalar(bytes[index])), .tertiary)
            index += 1
            skipSpace()
            if next == close {
                index += 1
                emit(String(UnicodeScalar(close)), .tertiary)
                return
            }
            while true {
                line(depth: depth + 1)
                skipSpace()
                if named {
                    emit(try string(), .keyword)
                    skipSpace()
                    guard next == UInt8(ascii: ":") else { throw Invalid() }
                    index += 1
                    emit(": ", .tertiary)
                }
                try value(depth: depth + 1)
                skipSpace()
                if next == UInt8(ascii: ",") {
                    index += 1
                    emit(",", .tertiary)
                } else if next == close {
                    index += 1
                    line(depth: depth)
                    emit(String(UnicodeScalar(close)), .tertiary)
                    return
                } else {
                    throw Invalid()
                }
            }
        }
    }

    static func lines(_ text: String) -> [CodeLine]? {
        guard text.utf8.count <= largest else { return nil }
        var printer = Printer(bytes: Array(text.utf8))
        do {
            try printer.value(depth: 0)
            printer.skipSpace()
            guard printer.next == nil else { return nil }
        } catch {
            return nil
        }
        var lines = printer.lines.map { CodeLine($0) }
        if printer.hidden > 0 {
            let more = NetworkFormat.count(printer.hidden, "more line")
            lines.append(CodeLine([LogRun("… \(more) not shown", .tertiary)]))
        }
        return lines
    }
}

extension UInt8 {
    fileprivate var isHexDigit: Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(self)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(self)
    }
}
