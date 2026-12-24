import Foundation

/// The downloaded text of one list, before its conditions are evaluated.
package struct FilterList: Sendable {
    /// What a list may do beyond blocking and hiding.
    package enum Trust: Int, Codable, Comparable, Sendable {
        /// No scriptlets.
        case none
        /// Scriptlets whose arguments cannot do harm.
        case scriptlets
        /// Every scriptlet, including those that put a list's own values into a page.
        case full

        package static func < (lhs: Trust, rhs: Trust) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    package let id: String
    package let main: [UInt8]
    /// The files that `!#include` names, by path from the folder of the main file.
    package let includes: [String: [UInt8]]
    package var trust: Trust

    package init(id: String, main: [UInt8], includes: [String: [UInt8]] = [:], trust: Trust = .none) {
        self.id = id
        self.main = main
        self.includes = includes
        self.trust = trust
    }

    package init(id: String, text: String, includes: [String: String] = [:], trust: Trust = .none) {
        self.init(
            id: id,
            main: Array(text.utf8),
            includes: includes.mapValues { Array($0.utf8) },
            trust: trust
        )
    }
}

/// The `! Key: value` pairs in the comments that open a list.
package struct FilterListMetadata: Equatable, Sendable {
    package private(set) var title: String?
    package private(set) var homepage: String?
    package private(set) var licence: String?
    /// How long a copy stays current.
    package private(set) var expires: TimeInterval?
    package private(set) var modified: Date?

    package init(_ list: [UInt8]) {
        for range in LineRanges(list) {
            let line = list[range].trimmed
            if line.isEmpty || line.starts(withText: "[") || line.starts(withText: "\u{FEFF}[") { continue }
            guard line.starts(withText: "!") || line.starts(withText: "# ") else { break }
            guard let colon = line.firstIndex(of: .character(":")) else { continue }
            let key = line[(line.startIndex + 1)..<colon].trimmed.text.lowercased()
            let value = line[(colon + 1)...].trimmed.text
            guard !value.isEmpty, !value.hasPrefix("%") else { continue }
            switch key {
            case "title": title = title ?? value
            case "homepage": homepage = homepage ?? value
            case "licence", "license": licence = licence ?? value
            case "expires": expires = expires ?? Self.interval(value)
            case "last modified": modified = modified ?? Self.date(value)
            default: break
            }
        }
    }

    static func interval(_ text: String) -> TimeInterval? {
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        guard let count = Double(digits), count > 0 else { return nil }
        let hour: TimeInterval = 3600
        let unit = text.dropFirst(digits.count).drop { $0 == " " }.first?.lowercased()
        return switch unit {
        case "w": count * 7 * 24 * hour
        case "h": count * hour
        case "m": count * 60
        default: count * 24 * hour
        }
    }

    /// Lists write dates in several ways. One that fits none of them says nothing about age.
    static func date(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in [
            "yyyy-MM-dd HH:mm zzz", "yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
            "dd MMM yyyy HH:mm zzz", "EEE, dd MMM yyyy HH:mm:ss zzz", "yyyy-MM-dd",
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }
}

/// The byte range of each line, without its line feed.
struct LineRanges: Sequence, IteratorProtocol {
    private let bytes: [UInt8]
    private var next_ = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
        // A byte order mark is not part of the first line.
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { next_ = 3 }
    }

    mutating func next() -> Range<Int>? {
        guard next_ < bytes.count else { return nil }
        let start = next_
        let end = bytes[start...].firstIndex(of: 0x0A) ?? bytes.count
        next_ = end + 1
        return start..<end
    }
}
