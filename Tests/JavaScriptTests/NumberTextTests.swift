import Foundation
import Testing

@testable import JavaScript

/// Compares number formatting and parsing with a reference that expands every digit of the binary value.
@Suite("Number text")
struct NumberTextTests {
    /// Every digit of a finite number, as text of the form 0.ddd… times a power of ten.
    private struct Expansion {
        let negative: Bool
        /// Significant digits without a leading zero. Empty for zero.
        var digits: [UInt8]
        /// How many digits precede the decimal point. Negative when zeros follow the point first.
        var point: Int

        init(_ value: Double) {
            negative = value < 0
            // The smallest double has 1074 digits after the point.
            var buffer = [CChar](repeating: 0, count: 1500)
            var end = Int(withVaList([abs(value)]) { vsnprintf(&buffer, buffer.count, "%.1074f", $0) })
            let whole = end - 1075
            while end > 0, buffer[end - 1] == 48 || buffer[end - 1] == 46 { end -= 1 }
            let all = buffer[..<end].filter { $0 != 46 }
            let zeros = all.prefix { $0 == 48 }.count
            digits = all.dropFirst(zeros).map { UInt8(bitPattern: $0) }
            point = whole - zeros
        }

        /// The integer nearest to the value times ten to the `places`, a tie up, with at least one digit.
        func integer(places: Int) -> String {
            let keep = point + places
            guard keep >= 0 else { return "0" }
            var kept = Array(digits.prefix(keep))
            kept += Array(repeating: 48, count: keep - kept.count)
            var carries = keep < digits.count && digits[keep] >= 53
            for index in kept.indices.reversed() where carries {
                carries = kept[index] == 57
                kept[index] = carries ? 48 : kept[index] + 1
            }
            if carries { kept.insert(49, at: 0) }
            return kept.isEmpty ? "0" : String(decoding: kept, as: UTF8.self)
        }

        var sign: String { negative ? "-" : "" }

        func fixed(_ fraction: Int) -> String {
            let text = integer(places: fraction)
            if fraction == 0 { return sign + text }
            let padded = String(repeating: "0", count: max(0, fraction + 1 - text.count)) + text
            return sign + padded.dropLast(fraction) + "." + padded.suffix(fraction)
        }

        func significant(_ count: Int) -> (digits: String, exponent: Int) {
            if digits.isEmpty { return (String(repeating: "0", count: count), 0) }
            let text = integer(places: count - point)
            return (String(text.prefix(count)), point - 1 + text.count - count)
        }

        func exponential(_ count: Int) -> String {
            let (text, exponent) = significant(count)
            let fraction = count > 1 ? "." + text.dropFirst() : ""
            return "\(sign)\(text.prefix(1))\(fraction)e\(exponent < 0 ? "-" : "+")\(abs(exponent))"
        }

        func precision(_ count: Int) -> String {
            let (text, exponent) = significant(count)
            if exponent < -6 || exponent >= count { return exponential(count) }
            if exponent < 0 { return sign + "0." + String(repeating: "0", count: -exponent - 1) + text }
            if exponent == count - 1 { return sign + text }
            return sign + text.prefix(exponent + 1) + "." + text.dropFirst(exponent + 1)
        }
    }

    private struct Generator: RandomNumberGenerator {
        var state: UInt64 = 0x1234_5678

        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var bits = state
            bits = (bits ^ (bits >> 30)) &* 0xbf58_476d_1ce4_e5b9
            bits = (bits ^ (bits >> 27)) &* 0x94d0_49bb_1331_11eb
            return bits ^ (bits >> 31)
        }
    }

    private static let boundaries: [Double] = {
        var values: [Double] = [
            0, 1.005, 0.5, 1.5, 2.5, 25, 35, 0.05, 1.45, 8.345, 9.5, 99.5, 0.95, 999_999.5, 1e21, 123.456,
            .leastNonzeroMagnitude, .leastNormalMagnitude, .leastNormalMagnitude.nextDown,
            .greatestFiniteMagnitude, 0x1p53, 0x1p63, 0x1p64, 0x1p64.nextDown, 0x1p116, 0x1p-128,
        ]
        for power in stride(from: -323, through: 308, by: 3) {
            let value = Double("1e\(power)")!
            values += [value, value.nextUp, value.nextDown, value * 5, value * 9.5]
        }
        return values.filter(\.isFinite)
    }()

    @Test("Rounded digits equal those of the full expansion, with every tie away from zero")
    func roundedDigits() {
        var random = Generator()
        /// The digits that put a tie at the last place, when the value has one.
        func check(_ value: Double, tieAt places: Int? = nil) {
            let expansion = Expansion(value)
            var fractions = [0, 2, Int.random(in: 1...27, using: &random)]
            fractions.append(Int.random(in: 28...100, using: &random))
            if let places, places >= 0 { fractions.append(places) }
            for fraction in fractions where abs(value) < 1e21 {
                let text = JSNumber.fixed(value, fraction: fraction).text
                #expect(text == expansion.fixed(fraction), "(\(value)).toFixed(\(fraction))")
            }
            var counts = [1, 4, Int.random(in: 2...19, using: &random)]
            counts.append(Int.random(in: 20...100, using: &random))
            if let places, expansion.point + places > 0 { counts.append(expansion.point + places) }
            for count in counts {
                let precision = JSNumber.precision(value, digits: count).text
                #expect(precision == expansion.precision(count), "(\(value)).toPrecision(\(count))")
                let exponential = JSNumber.exponential(value, fraction: count - 1).text
                #expect(exponential == expansion.exponential(count), "(\(value)).toExponential(\(count - 1))")
            }
        }
        for value in Self.boundaries { check(value) }
        for _ in 0..<500 {
            let any = Double(bitPattern: random.next())
            if any.isFinite { check(any) }
            check(Double(bitPattern: random.next() >> UInt64.random(in: 12...63, using: &random)))
            check(Double(Int.random(in: -1_000_000...1_000_000, using: &random)) / 1000)
            // An odd number over two to the n ends in a five at decimal place n, a tie one place earlier.
            let places = Int.random(in: 1...40, using: &random)
            let odd = Double(Int.random(in: 0...(1 << 20), using: &random) * 2 + 1)
            check(odd * Double(sign: .plus, exponent: -places, significand: 1), tieAt: places - 1)
            // So does an integer that ends in a five and zeros.
            check((odd * 10 + 5) * pow(10, Double(places % 12)), tieAt: -(places % 12) - 1)
        }
    }

    @Test("The shortest text converts back to the number, and no parse differs from the C library")
    func shortestAndParsed() {
        var random = Generator()
        func check(_ literal: String) {
            let expected = strtod(literal, nil)
            #expect(JSNumber.parse(literal).bitPattern == expected.bitPattern, "\(literal)")
            #expect(
                JSInterpreter.parseFloat(JSString(literal + "px")).bitPattern == expected.bitPattern,
                "\(literal)"
            )
        }
        var values = Self.boundaries
        for _ in 0..<3000 {
            values.append(Double(bitPattern: random.next()))
            let odd = Double(Int.random(in: 0...(1 << 40), using: &random))
            values.append(
                odd * Double(sign: .plus, exponent: -Int.random(in: 0...60, using: &random), significand: 1)
            )
        }
        for value in values where value.isFinite {
            let (digits, exponent) = JSNumber.shortestDigits(abs(value))
            let shortest = String(decoding: digits, as: UTF8.self) + "e\(exponent - digits.count + 1)"
            #expect(strtod(shortest, nil) == abs(value))
            let description = abs(value).description.split(separator: "e")[0].filter { $0 != "." }
            let significant = description.drop { $0 == "0" }.reversed().drop { $0 == "0" }.count
            #expect(value == 0 || digits.count == significant, "\(value)")
            #expect(JSNumber.parse(JSNumber.string(from: value)) == value, "\(value)")
            check(value.description)
        }
        for _ in 0..<5000 {
            var literal = Bool.random(using: &random) ? "-" : ""
            func digits(_ limit: Int) -> String {
                String(
                    (0..<Int.random(in: 1...limit, using: &random)).map { _ in
                        "0123456789".randomElement(using: &random)!
                    }
                )
            }
            let whole = Int.random(in: 0...3, using: &random)
            if whole > 0 { literal += digits(whole == 1 ? 3 : 24) }
            if whole == 0 || Bool.random(using: &random) { literal += "." + digits(whole == 1 ? 24 : 6) }
            if Bool.random(using: &random) { literal += "e\(Int.random(in: -340...320, using: &random))" }
            check(literal)
        }
        for literal in ["5.", "5.e3", ".5e1", "+.5", "-0", "0e999", "1e400", "-1e-400", "1e22", "1e23"] {
            check(literal)
        }
        let huge = "9".repeated(30)
        check("1e" + huge)
        check("1e-" + huge)
        check("0." + "0".repeated(400) + "1e401")
        check("1" + "0".repeated(400) + "e-400")
    }

    @Test("Only a complete literal between white space is a number, and a prefix is enough for parseFloat")
    func literalBounds() {
        let space = "\u{FEFF}\t\u{A0}\u{2003}\r\n\u{2028}\u{3000} \u{0B}\u{0C}"
        #expect(JSNumber.parse(space + "-12.5e1" + space) == -125)
        #expect(JSNumber.parse(space) == 0)
        #expect(JSNumber.parse(space + "0x1F" + space) == 31)
        #expect(JSNumber.parse("-Infinity ") == -.infinity)
        for text in [
            "1 2", ".", "-", "e5", ".e5", "1e", "1e+", "0x", "+0x1", "0b2", "Infinityx", "é", "1é",
            "\u{200B}1",
        ] {
            #expect(JSNumber.parse(text).isNaN, "\(text)")
        }
        #expect(JSInterpreter.parseFloat(JSString(space + "-1.5.5")) == -1.5)
        #expect(JSInterpreter.parseFloat("1e+") == 1)
        #expect(JSInterpreter.parseFloat("Infinityx") == .infinity)
        #expect(JSInterpreter.parseFloat(".e1").isNaN)
        #expect(JSInterpreter.parseInt(JSString(space + "-0x1Fg"), radix: 0) == -31)
        #expect(JSInterpreter.parseInt("0x", radix: 16).isNaN)
        #expect(JSInterpreter.parseInt("129", radix: 8) == 10)
    }

    @Test("A power-of-two radix writes the exact value and other radices write integers exactly")
    func radixText() {
        var random = Generator()
        for _ in 0..<1000 {
            let integer =
                Int.random(in: -(1 << 53)...(1 << 53), using: &random)
                >> Int.random(in: 0...52, using: &random)
            let radix = Int.random(in: 2...36, using: &random)
            #expect(JSNumber.string(from: Double(integer), radix: radix) == String(integer, radix: radix))
        }
        for value in Self.boundaries where value > 0 {
            for (radix, bits) in [(2, 1), (4, 2), (16, 4), (32, 5)] {
                let parts = JSNumber.string(from: value, radix: radix).split(separator: ".")
                var read = 0.0
                for (index, digit) in parts[0].reversed().enumerated() {
                    let weight = scalbn(
                        Double(digit.wholeNumberValue ?? Int(digit.asciiValue! - 87)),
                        index * bits
                    )
                    read += weight
                }
                for (index, digit) in (parts.count > 1 ? Array(parts[1]) : []).enumerated() {
                    // Scaled in two steps, so that a digit below the smallest normal number stays exact.
                    read += scalbn(
                        Double(digit.wholeNumberValue ?? Int(digit.asciiValue! - 87)),
                        -(index + 1) * bits
                    )
                }
                #expect(read == value, "\(value) in radix \(radix)")
            }
        }
        #expect(JSNumber.string(from: -255.5, radix: 16) == "-ff.8")
        #expect(JSNumber.string(from: 0.1, radix: 3) == "0.0022002200220022002200220022002201")
    }
}

extension String {
    fileprivate func repeated(_ count: Int) -> String { String(repeating: self, count: count) }
}
