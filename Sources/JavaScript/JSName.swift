/// ECMAScript compares decoded names by code unit. Swift String equality also
/// accepts canonically equivalent sequences. Comparing the UTF-8 views preserves
/// exact identity for Swift strings without allocating an array of code units.
struct JSName: Hashable {
    let text: String

    init(_ text: String) { self.text = text }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    func hash(into hasher: inout Hasher) {
        var text = text
        text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}

extension Dictionary where Key == JSName {
    subscript(_ name: String) -> Value? {
        get { self[JSName(name)] }
        set { self[JSName(name)] = newValue }
    }
}
