/// The order in which a collator puts ASCII characters.
///
/// The collation algorithm compares texts by the first characters whose primary weights differ. Only if
/// there are none, accents and then case decide. ASCII characters differ in their primary weights and in
/// their case, so two numbers for each of them are enough.
struct JSCollationTable {
    private struct Weights {
        /// 0 if the order ignores the character.
        var primary: UInt8
        var tertiary: UInt8
    }

    /// The primary weight of characters that need the library: some locales order "ch" as one letter.
    private static let undecided: UInt8 = .max
    private let weights: [Weights]

    /// Reads the weights from sort keys, which can be compared byte by byte. Nil if they have more levels
    /// than the table.
    init?(_ collator: UnicodeLibrary.Handle?) {
        let sortKey:
            @convention(c) (
                UnicodeLibrary.Handle?, UnicodeLibrary.ConstantUnits, Int32, UnsafeMutablePointer<UInt8>,
                Int32
            ) -> Int32 = UnicodeLibrary.function("ucol_getSortKey")
        let levels = (0..<128).map { character -> [[UInt8]] in
            let key = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64) { key in
                let length = withUnsafePointer(to: UInt16(character)) {
                    sortKey(collator, $0, 1, key.baseAddress!, 64)
                }
                // A zero ends the key.
                return length <= 64 ? Array(key[..<max(Int(length) - 1, 0)]) : []
            }
            return key.split(separator: 1, omittingEmptySubsequences: false).map(Array.init)
        }
        let digit = levels[0x30]
        guard digit.count <= 3 else { return nil }
        let primary = Self.ranks(levels.map { $0.first ?? [] })
        let tertiary = Self.ranks(levels.map { $0.count > 2 ? $0[2] : [] })
        var weights = (0..<128).map { character -> Weights in
            let level = levels[character]
            let isIgnored = level.allSatisfy(\.isEmpty)
            let isPlain = level.count == digit.count && level.dropFirst().first == digit.dropFirst().first
            return Weights(
                primary: isIgnored
                    ? 0 : isPlain && !level[0].isEmpty ? primary[character] : Self.undecided,
                tertiary: tertiary[character]
            )
        }
        for character in Self.contractedCharacters(collator) { weights[character].primary = Self.undecided }
        self.weights = weights
    }

    /// The position of each key among all different ones, starting with 1.
    private static func ranks(_ keys: [[UInt8]]) -> [UInt8] {
        let ordered = Set(keys).sorted { $0.lexicographicallyPrecedes($1) }
        // There are at most as many as characters.
        return keys.map { UInt8((ordered.firstIndex(of: $0) ?? 0) + 1) }
    }

    /// The characters of all ASCII texts that have weights of their own.
    private static func contractedCharacters(_ collator: UnicodeLibrary.Handle?) -> Set<Int> {
        typealias Units = UnsafeMutablePointer<UInt16>
        let makeSet: @convention(c) () -> OpaquePointer? = UnicodeLibrary.function("uset_openEmpty")
        let closeSet: @convention(c) (OpaquePointer?) -> Void = UnicodeLibrary.function("uset_close")
        let itemCount: @convention(c) (OpaquePointer?) -> Int32 = UnicodeLibrary.function("uset_getItemCount")
        let item:
            @convention(c) (
                OpaquePointer?, Int32, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>, Units, Int32,
                UnicodeLibrary.StatusPointer
            ) -> Int32 = UnicodeLibrary.function("uset_getItem")
        let readContractions:
            @convention(c) (
                UnicodeLibrary.Handle?, OpaquePointer?, OpaquePointer?, Int8, UnicodeLibrary.StatusPointer
            ) -> Void = UnicodeLibrary.function("ucol_getContractionsAndExpansions")
        let set = makeSet()
        defer { closeSet(set) }
        var status: UnicodeLibrary.Status = 0
        readContractions(collator, set, nil, 1, &status)
        guard status <= 0 else { return Set(0..<128) }
        var characters = Set<Int>()
        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 64) { text in
            for index in 0..<itemCount(set) {
                var (start, end): (Int32, Int32) = (0, 0)
                var status: UnicodeLibrary.Status = 0
                let length = Int(item(set, index, &start, &end, text.baseAddress!, 64, &status))
                // Items without a text are ranges of characters. No ASCII contraction has 64.
                guard length > 0, length <= 64, text[..<length].allSatisfy({ $0 < 128 }) else { continue }
                characters.formUnion(text[..<length].map(Int.init))
            }
        }
        return characters
    }

    /// -1, 0 or 1, or nil if the library has to decide.
    func compare(_ first: JSTextView, _ second: JSTextView) -> Double? {
        guard let left = first.narrow, let right = second.narrow else { return nil }
        return weights.withUnsafeBufferPointer { weights in
            var (index, other) = (0, 0)
            var difference = 0
            while true {
                var (a, b) = (Weights(primary: 0, tertiary: 0), Weights(primary: 0, tertiary: 0))
                while index < first.count, a.primary == 0 {
                    a = weights[Int(left[index])]
                    index += 1
                }
                while other < second.count, b.primary == 0 {
                    b = weights[Int(right[other])]
                    other += 1
                }
                if a.primary == Self.undecided || b.primary == Self.undecided { return nil }
                if a.primary != b.primary { return a.primary < b.primary ? -1 : 1 }
                if a.primary == 0 { return Double(difference.signum()) }
                if difference == 0 { difference = Int(a.tertiary) - Int(b.tertiary) }
            }
        }
    }
}
