import Foundation

/// The value of `removeparam`: which parameters a rule takes out of an address.
struct QueryParameterFilter {
    private enum Test {
        case all
        case name(String)
        case expression(NSRegularExpression)
    }

    private let test: Test
    private let isNegated: Bool

    init?(_ value: String) {
        isNegated = value.hasPrefix("~")
        let body = isNegated ? String(value.dropFirst()) : value
        if body.isEmpty {
            test = .all
        } else if body.hasPrefix("/") {
            guard let expression = Self.expression(body) else { return nil }
            test = .expression(expression)
        } else {
            test = .name(body)
        }
    }

    /// `/pattern/` or `/pattern/i`.
    static func expression(_ value: String) -> NSRegularExpression? {
        let body = value.hasPrefix("~") ? value.dropFirst() : value[...]
        guard body.hasPrefix("/"), let end = body.lastIndex(of: "/"), end > body.startIndex else {
            return nil
        }
        let flags = body[body.index(after: end)...]
        return try? NSRegularExpression(
            pattern: String(body[body.index(after: body.startIndex)..<end]),
            options: flags.contains("i") ? [.caseInsensitive] : []
        )
    }

    private func removes(_ parameter: Substring) -> Bool {
        let matches =
            switch test {
            case .all: true
            case .name(let name): Self.decoded(parameter.prefix { $0 != "=" }) == name
            case .expression(let expression):
                {
                    let text = Self.decoded(parameter)
                    let range = NSRange(location: 0, length: text.utf16.count)
                    return expression.firstMatch(in: text, range: range) != nil
                }()
            }
        return matches != isNegated
    }

    private static func decoded(_ text: Substring) -> String {
        text.replacing("+", with: " ").removingPercentEncoding ?? String(text)
    }

    /// Leaves the parameters that stay exactly as they were written.
    func apply(to url: URL) -> URL? {
        let text = url.absoluteString
        guard let question = text.firstIndex(of: "?") else { return nil }
        let queryStart = text.index(after: question)
        let queryEnd = text[queryStart...].firstIndex(of: "#") ?? text.endIndex
        let parameters = text[queryStart..<queryEnd].split(separator: "&", omittingEmptySubsequences: false)
        let kept = parameters.filter { $0.isEmpty || !removes($0) }
        guard kept.count != parameters.count else { return nil }
        let query = kept.joined(separator: "&")
        return URL(string: text[..<question] + (query.isEmpty ? "" : "?" + query) + text[queryEnd...])
    }
}
