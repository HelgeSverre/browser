extension Node {
    package func nonNegativeInteger(_ attribute: String) -> Int? {
        guard let n = htmlInteger(attribute), n >= 0, n <= Int32.max else { return nil }
        return n
    }

    /// HTML integer parsing consumes a signed decimal prefix. Preserve
    /// overflow beyond the IDL range so callers can clamp or use a default.
    package func htmlInteger(_ name: String) -> Int? {
        guard let raw = self[name] else { return nil }
        var input = raw.utf8.drop(while: isHTMLSpace)
        let negative = input.first == 45
        if negative || input.first == 43 { input = input.dropFirst() }
        guard let first = input.first, (48...57).contains(first) else { return nil }
        var value = 0
        for digit in input {
            guard (48...57).contains(digit) else { break }
            let n = Int(digit - 48)
            guard value <= (Int.max - n) / 10 else { return negative ? .min : .max }
            value = value * 10 + n
        }
        return negative ? -value : value
    }
}
