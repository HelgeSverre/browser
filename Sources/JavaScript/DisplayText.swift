/// When a host requests a byte limit, drop any partial final UTF-8 scalar.
package func jsDisplayText(_ text: String, limit: Int = .max) -> String {
    guard text.utf8.count > limit else { return text }
    var bytes = text.utf8.prefix(max(0, limit))
    while true {
        if let value = String(validating: bytes, as: UTF8.self) { return value }
        bytes = bytes.dropLast()
    }
}
