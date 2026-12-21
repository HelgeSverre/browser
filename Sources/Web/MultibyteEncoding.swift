import Foundation

/// WHATWG Encoding §§10–13. Each decoder retains an incomplete prefix between
/// chunks. An invalid trail must not swallow a following ASCII delimiter.
package enum MultibyteEncoding: String, Sendable {
    case big5, gbk, gb18030
    case eucJP = "euc-jp"
    case iso2022JP = "iso-2022-jp"
    case shiftJIS = "shift_jis"
    case eucKR = "euc-kr"

    enum Mode { case ascii, roman, katakana, jis }

    struct Decoder {
        private var pending: [UInt8] = []
        private var mode = Mode.ascii
        private var afterEscape = false

        mutating func decode(
            _ input: [UInt8],
            as encoding: MultibyteEncoding,
            stream: Bool,
            onError: () throws -> Unicode.Scalar
        ) rethrows -> String {
            let bytes = pending.isEmpty ? input : pending + input
            pending = []
            var result = String.UnicodeScalarView()
            result.reserveCapacity(bytes.count)
            var i = 0
            while i < bytes.count {
                if bytes[i] == 0 && (encoding != .iso2022JP || mode == .ascii || mode == .roman) {
                    afterEscape = false
                    result.append("\0")
                    i += 1
                    continue
                }
                let start = i
                let scalar = next(bytes, &i, encoding, stream, &result)
                if i == start {
                    pending = Array(bytes[start...])
                    break
                }
                if let scalar {
                    result.append(try scalar == 0 ? onError() : Unicode.Scalar(scalar)!)
                }
            }
            return String(result)
        }

        // nil means a shift or partial sequence. Unmapped index entries are zero.
        private mutating func next(
            _ bytes: [UInt8],
            _ i: inout Int,
            _ encoding: MultibyteEncoding,
            _ stream: Bool,
            _ result: inout String.UnicodeScalarView
        ) -> UInt32? {
            let start = i
            let lead = Int(bytes[i])
            i += 1
            if encoding == .iso2022JP { return iso2022(bytes, &i, lead, stream) }
            if lead < 128 { return UInt32(lead) }
            let chinese = encoding == .gbk || encoding == .gb18030
            if chinese && lead == 0x80 { return 0x20AC }
            if encoding == .shiftJIS {
                if lead == 0x80 { return 0x80 }
                if (0xA1...0xDF).contains(lead) { return UInt32(lead + 0xFF61 - 0xA1) }
                guard (0x81...0x9F).contains(lead) || (0xE0...0xFC).contains(lead) else { return 0 }
            } else if encoding == .eucJP {
                guard lead == 0x8E || lead == 0x8F || (0xA1...0xFE).contains(lead) else { return 0 }
            } else if !(0x81...0xFE).contains(lead) {
                return 0
            }
            guard i < bytes.count else {
                if stream {
                    i = start
                    return nil
                }
                return 0
            }
            var trail = Int(bytes[i])
            i += 1
            if chinese && (0x30...0x39).contains(trail) {
                if i < bytes.count && !(0x81...0xFE).contains(bytes[i]) {
                    i = start + 1
                    return 0
                }
                guard i + 1 < bytes.count else {
                    if stream {
                        i = start
                        return nil
                    }
                    i = bytes.count
                    return 0
                }
                guard (0x30...0x39).contains(bytes[i + 1]) else {
                    i = start + 1
                    return 0
                }
                let p =
                    (lead - 0x81) * 12600 + (trail - 0x30) * 1260 + (Int(bytes[i]) - 0x81) * 10
                    + Int(bytes[i + 1]) - 0x30
                i += 2
                guard p <= 39419 || (189000...1_237_575).contains(p) else { return 0 }
                if p == 7457 { return 0xE7C7 }
                let range = EncodingIndex.ranges.last { $0.pointer <= p }!
                return UInt32(range.scalar + p - range.pointer)
            }
            var scalar: UInt32 = 0
            switch encoding {
            case .big5:
                if (0x40...0x7E).contains(trail) || (0xA1...0xFE).contains(trail) {
                    let p = (lead - 0x81) * 157 + trail - (trail < 0x7F ? 0x40 : 0x62)
                    switch p {
                    case 1133, 1135, 1164, 1166:
                        result.append(p < 1164 ? "Ê" : "ê")
                        return p == 1133 || p == 1164 ? 0x304 : 0x30C
                    default: scalar = EncodingIndex.big5[p]
                    }
                }
            case .gbk, .gb18030:
                if (0x40...0xFE).contains(trail) && trail != 0x7F {
                    scalar = EncodingIndex.gb18030[(lead - 0x81) * 190 + trail - (trail < 0x7F ? 0x40 : 0x41)]
                }
            case .eucKR:
                if (0x41...0xFE).contains(trail) {
                    scalar = EncodingIndex.korean[(lead - 0x81) * 190 + trail - 0x41]
                }
            case .shiftJIS:
                if (0x40...0xFC).contains(trail) && trail != 0x7F {
                    let p = (lead - (lead < 0xA0 ? 0x81 : 0xC1)) * 188 + trail - (trail < 0x7F ? 0x40 : 0x41)
                    scalar = (8836...10715).contains(p) ? UInt32(0xE000 + p - 8836) : EncodingIndex.jis0208[p]
                }
            case .eucJP:
                if lead == 0x8E {
                    if (0xA1...0xDF).contains(trail) { scalar = UInt32(0xFF61 + trail - 0xA1) }
                } else if (0xA1...0xFE).contains(trail) {
                    if lead == 0x8F {
                        guard i < bytes.count else {
                            if stream {
                                i = start
                                return nil
                            }
                            return 0
                        }
                        let second = trail
                        trail = Int(bytes[i])
                        i += 1
                        if (0xA1...0xFE).contains(trail) {
                            scalar = EncodingIndex.jis0212[(second - 0xA1) * 94 + trail - 0xA1]
                        }
                    } else {
                        scalar = EncodingIndex.jis0208[(lead - 0xA1) * 94 + trail - 0xA1]
                    }
                }
            case .iso2022JP: preconditionFailure()
            }
            if scalar == 0 && trail < 0x80 { i -= 1 }
            return scalar
        }

        private mutating func iso2022(_ bytes: [UInt8], _ i: inout Int, _ lead: Int, _ stream: Bool)
            -> UInt32?
        {
            if lead == 0x1B {
                if i == bytes.count || (i + 1 == bytes.count && (bytes[i] == 0x24 || bytes[i] == 0x28)) {
                    if stream {
                        i -= 1
                        return nil
                    }
                    afterEscape = false
                    return 0
                }
                guard i + 1 < bytes.count else {
                    afterEscape = false
                    return 0
                }
                switch (bytes[i], bytes[i + 1]) {
                case (0x28, 0x42): mode = .ascii
                case (0x28, 0x4A): mode = .roman
                case (0x28, 0x49): mode = .katakana
                case (0x24, 0x40), (0x24, 0x42): mode = .jis
                default:
                    afterEscape = false
                    return 0
                }
                i += 2
                defer { afterEscape = true }
                return afterEscape ? 0 : nil
            }
            afterEscape = false
            switch mode {
            case .ascii, .roman:
                if mode == .roman && lead == 0x5C { return 0xA5 }
                if mode == .roman && lead == 0x7E { return 0x203E }
                return lead < 128 && lead != 14 && lead != 15 ? UInt32(lead) : 0
            case .katakana:
                return (0x21...0x5F).contains(lead) ? UInt32(0xFF61 + lead - 0x21) : 0
            case .jis:
                guard (0x21...0x7E).contains(lead) else { return 0 }
                guard i < bytes.count else {
                    if stream {
                        i -= 1
                        return nil
                    }
                    return 0
                }
                let trail = Int(bytes[i])
                if trail != 0x1B { i += 1 }
                guard (0x21...0x7E).contains(trail) else { return 0 }
                return EncodingIndex.jis0208[(lead - 0x21) * 94 + trail - 0x21]
            }
        }
    }
}
