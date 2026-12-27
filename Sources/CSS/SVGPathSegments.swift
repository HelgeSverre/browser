import Foundation

/// The commands of SVG path data in a CSS string. CSS Shapes 1 rejects data with an error.
package struct SVGPathSegments: Equatable, Sendable {
    package struct Segment: Equatable, Sendable {
        package let command: Character
        package let values: [Double]
    }

    package let segments: [Segment]

    package init?(_ data: String) {
        var scanner = Scanner(bytes: Array(data.utf8))
        var segments: [Segment] = []
        var command: UInt8?
        while scanner.skipSeparators() {
            if let next = scanner.command() {
                command = next
            } else {
                // Coordinates after the first pair of a move draw lines.
                if command == UInt8(ascii: "M") { command = UInt8(ascii: "L") }
                if command == UInt8(ascii: "m") { command = UInt8(ascii: "l") }
                if command.map(Self.count) == 0 { return nil }
            }
            guard let command, !segments.isEmpty || command | 0x20 == UInt8(ascii: "m") else { return nil }
            var values: [Double] = []
            for index in 0..<Self.count(command) {
                let isArc = command | 0x20 == UInt8(ascii: "a")
                guard scanner.skipSeparators(),
                    let value = isArc && (index == 3 || index == 4) ? scanner.flag() : scanner.number()
                else { return nil }
                values.append(value)
            }
            segments.append(Segment(command: Character(UnicodeScalar(command)), values: values))
        }
        guard !segments.isEmpty else { return nil }
        self.segments = segments
    }

    /// The same path without relative commands.
    package var absolute: [Segment] {
        var start = SIMD2<Double>.zero
        var current = SIMD2<Double>.zero
        return segments.map { segment in
            let name = Character(segment.command.uppercased())
            let origin = segment.command.isLowercase ? current : .zero
            var values = segment.values
            switch name {
            case "H":
                values[0] += origin.x
                current.x = values[0]
            case "V":
                values[0] += origin.y
                current.y = values[0]
            case "Z": current = start
            default:
                // An arc starts with its radii, rotation and flags.
                for index in (name == "A" ? 5 : 0)..<values.count {
                    values[index] += origin[(index - (name == "A" ? 5 : 0)) % 2]
                }
                current = SIMD2(values[values.count - 2], values[values.count - 1])
                if name == "M" { start = current }
            }
            return Segment(command: name, values: values)
        }
    }

    package var text: String {
        segments.map { segment in
            let name = segment.command == "z" ? "Z" : String(segment.command)
            return ([name] + segment.values.map(cssOMNumber)).joined(separator: " ")
        }.joined(separator: " ")
    }

    private static func count(_ command: UInt8) -> Int {
        switch command | 0x20 {
        case UInt8(ascii: "z"): 0
        case UInt8(ascii: "h"), UInt8(ascii: "v"): 1
        case UInt8(ascii: "s"), UInt8(ascii: "q"): 4
        case UInt8(ascii: "c"): 6
        case UInt8(ascii: "a"): 7
        default: 2
        }
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        /// Returns whether anything follows.
        mutating func skipSeparators() -> Bool {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0C, 0x0D, 0x2C].contains(bytes[index]) {
                index += 1
            }
            return index < bytes.count
        }

        mutating func command() -> UInt8? {
            guard "mlhvcsqtaz".utf8.contains(bytes[index] | 0x20), bytes[index] >= 0x41 else { return nil }
            defer { index += 1 }
            return bytes[index]
        }

        mutating func flag() -> Double? {
            guard bytes[index] == 0x30 || bytes[index] == 0x31 else { return nil }
            defer { index += 1 }
            return Double(bytes[index] - 0x30)
        }

        mutating func number() -> Double? {
            let start = index
            func isDigit(_ position: Int) -> Bool {
                position < bytes.count && (0x30...0x39).contains(bytes[position])
            }
            func isSign(_ position: Int) -> Bool {
                position < bytes.count && (bytes[position] == 0x2B || bytes[position] == 0x2D)
            }
            if isSign(index) { index += 1 }
            while isDigit(index) { index += 1 }
            if index < bytes.count, bytes[index] == 0x2E {
                index += 1
                while isDigit(index) { index += 1 }
            }
            if index < bytes.count, bytes[index] | 0x20 == 0x65 {
                let digits = isSign(index + 1) ? index + 2 : index + 1
                if isDigit(digits) {
                    index = digits
                    while isDigit(index) { index += 1 }
                }
            }
            guard let value = Double(String(decoding: bytes[start..<index], as: UTF8.self)), value.isFinite
            else { return nil }
            return value
        }
    }
}
