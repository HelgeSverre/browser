import Foundation

extension WebTextEncoding {
    /// HTML uses UTF-8 for output when the document was decoded as UTF-16.
    var output: Self {
        switch self {
        case .utf16BE, .utf16LE: .utf8
        default: self
        }
    }

    func encode(_ text: String, unrepresentable: (UInt32) -> String) -> [UInt8] {
        switch self {
        case .utf8, .utf16LE, .utf16BE: return Array(text.utf8)
        case .singleByte(let codec):
            var bytes: [UInt8] = []
            for s in text.unicodeScalars {
                if s.value < 128 {
                    bytes.append(UInt8(s.value))
                } else if codec == .xUserDefined && (0xF780...0xF7FF).contains(s.value) {
                    bytes.append(UInt8(s.value - 0xF700))
                } else if let unit = UInt16(exactly: s.value), let index = codec.table?.firstIndex(of: unit) {
                    bytes.append(UInt8(index + 128))
                } else {
                    bytes += unrepresentable(s.value).utf8
                }
            }
            return bytes
        case .multibyte(let encoding):
            return encoding.encode(text, unrepresentable: unrepresentable)
        }
    }
}

extension MultibyteEncoding {
    // Encoding §5 defines which pointer to use when a character occurs twice.
    private static func reverse(
        _ index: [UInt32],
        excluding: Range<Int> = 0..<0,
        preferLast: Set<UInt32> = []
    ) -> [UInt32: Int] {
        var result: [UInt32: Int] = [:]
        for (p, scalar) in index.enumerated() where scalar != 0 && !excluding.contains(p) {
            if result[scalar] == nil || preferLast.contains(scalar) { result[scalar] = p }
        }
        return result
    }
    private static let traditional = reverse(
        EncodingIndex.big5,
        excluding: 0..<(32 * 157),
        preferLast: [0x2550, 0x255E, 0x2561, 0x256A, 0x5341, 0x5345]
    )
    private static let korean = reverse(EncodingIndex.korean)
    private static let jis = reverse(EncodingIndex.jis0208)
    private static let shifted = reverse(EncodingIndex.jis0208, excluding: 8272..<8836)
    private static let simplified = reverse(EncodingIndex.gb18030)

    // Compatibility mappings for GB18030-2005 are intentionally asymmetric.
    private static let compatibility: [UInt32: UInt16] = [
        0xE78D: 0xA6D9, 0xE78E: 0xA6DA, 0xE78F: 0xA6DB, 0xE790: 0xA6DC, 0xE791: 0xA6DD,
        0xE792: 0xA6DE, 0xE793: 0xA6DF, 0xE794: 0xA6EC, 0xE795: 0xA6ED, 0xE796: 0xA6F3,
        0xE81E: 0xFE59, 0xE826: 0xFE61, 0xE82B: 0xFE66, 0xE82C: 0xFE67, 0xE832: 0xFE6D,
        0xE843: 0xFE7E, 0xE854: 0xFE90, 0xE864: 0xFEA0,
    ]

    fileprivate func encode(_ text: String, unrepresentable: (UInt32) -> String) -> [UInt8] {
        var mode = Mode.ascii
        var bytes: [UInt8] = []
        func shift(_ target: Mode) {
            guard mode != target else { return }
            mode = target
            switch target {
            case .ascii: bytes += [0x1B, 0x28, 0x42]
            case .roman: bytes += [0x1B, 0x28, 0x4A]
            case .jis: bytes += [0x1B, 0x24, 0x42]
            case .katakana: preconditionFailure()
            }
        }
        func pair(_ a: Int, _ b: Int) {
            bytes.append(UInt8(a))
            bytes.append(UInt8(b))
        }
        for scalar in text.unicodeScalars {
            var c = scalar.value
            if c < 128 {
                if mode != .roman || c == 0x5C || c == 0x7E { shift(.ascii) }
                if self == .iso2022JP && (c == 14 || c == 15 || c == 27) {
                    bytes += unrepresentable(0xFFFD).utf8
                } else {
                    bytes.append(UInt8(c))
                }
                continue
            }
            switch self {
            case .big5:
                if let p = Self.traditional[c] {
                    let trail = p % 157
                    pair(p / 157 + 0x81, trail + (trail < 63 ? 0x40 : 0x62))
                    continue
                }
            case .eucKR:
                if let p = Self.korean[c] {
                    pair(p / 190 + 0x81, p % 190 + 0x41)
                    continue
                }
            case .gb18030, .gbk:
                if c == 0xE5E5 { break }
                if c == 0x20AC && self == .gbk {
                    bytes.append(0x80)
                    continue
                }
                if let code = Self.compatibility[c] {
                    pair(Int(code >> 8), Int(code & 255))
                    continue
                }
                if let p = Self.simplified[c] {
                    let trail = p % 190
                    pair(p / 190 + 0x81, trail + (trail < 63 ? 0x40 : 0x41))
                    continue
                }
                if self == .gb18030, let range = EncodingIndex.ranges.last(where: { $0.scalar <= Int(c) }) {
                    let p = c == 0xE7C7 ? 7457 : range.pointer + Int(c) - range.scalar
                    pair(0x81 + p / 12600, 0x30 + p / 1260 % 10)
                    pair(0x81 + p / 10 % 126, 0x30 + p % 10)
                    continue
                }
            case .shiftJIS, .eucJP, .iso2022JP:
                if c == 0x80 && self == .shiftJIS {
                    bytes.append(0x80)
                    continue
                }
                if c == 0xA5 || c == 0x203E {
                    if self == .iso2022JP { shift(.roman) }
                    bytes.append(c == 0xA5 ? 0x5C : 0x7E)
                    continue
                }
                if (0xFF61...0xFF9F).contains(c) {
                    if self != .iso2022JP {
                        if self == .eucJP { bytes.append(0x8E) }
                        bytes.append(UInt8(c - 0xFF61 + 0xA1))
                        continue
                    }
                    c = EncodingIndex.katakana[Int(c - 0xFF61)]
                }
                if c == 0x2212 { c = 0xFF0D }
                if self == .shiftJIS {
                    if let p = Self.shifted[c] {
                        let lead = p / 188
                        let trail = p % 188
                        pair(lead + (lead < 0x1F ? 0x81 : 0xC1), trail + (trail < 63 ? 0x40 : 0x41))
                        continue
                    }
                } else if let p = Self.jis[c] {
                    if self == .iso2022JP { shift(.jis) }
                    let offset = self == .eucJP ? 0xA1 : 0x21
                    pair(p / 94 + offset, p % 94 + offset)
                    continue
                }
            }
            if mode == .jis { shift(.ascii) }
            bytes += unrepresentable(c).utf8
        }
        shift(.ascii)
        return bytes
    }
}
