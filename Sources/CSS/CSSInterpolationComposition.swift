/// Web Animations §5.2. Numeric components of a computed value use the same
/// matching rules for interpolation, addition and accumulation. The latter
/// two both sum components for these property types.
enum CSSValueCombination {
    case interpolate(Double)
    case add

    func number(_ a: Double, _ b: Double) -> Double {
        switch self {
        case .interpolate(let progress): a + (b - a) * progress
        case .add: a + b
        }
    }

    func discrete<T>(_ a: T, _ b: T) -> T {
        if case .interpolate(let progress) = self, progress < 0.5 { return a }
        return b
    }

    func length(_ a: String, _ b: String, nonNegative: Bool, context: CSSInterpolationContext) -> String? {
        switch self {
        case .interpolate(let progress):
            CSSInterpolation.interpolateLengthPercent(
                from: a,
                to: b,
                progress: progress,
                nonNegative: nonNegative,
                context: context
            )
        case .add:
            CSSInterpolation.addLengthPercent(a, b, nonNegative: nonNegative, context: context)
        }
    }
}

extension CSSInterpolation {
    /// Repeat each computed list to their least common multiple. Parse
    /// each input once, even when the two list lengths are coprime.
    static func combineLayers<Value>(
        _ first: [String],
        _ second: [String],
        parse: (String) -> Value?,
        combine: (Value, Value) -> String?
    ) -> String? {
        guard let count = safeLCM(first.count, second.count) else { return nil }
        let a = first.compactMap(parse)
        let b = second.compactMap(parse)
        guard a.count == first.count, b.count == second.count else { return nil }
        var result: [String] = []
        for index in 0..<count {
            guard let layer = combine(a[index % a.count], b[index % b.count]) else { return nil }
            result.append(layer)
        }
        return result.joined(separator: ", ")
    }
}
