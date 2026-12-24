/// What `!#if` conditions can ask about this browser.
package struct FilterEnvironment: Sendable, Equatable {
    /// `ext_ublock` is true because lists use it for the syntax that we follow, and
    /// `cap_user_stylesheet` because page styles cannot override ours.
    package static let current = FilterEnvironment(holds: ["true", "ext_ublock", "cap_user_stylesheet"])

    private static let known: Set<String> = [
        "true", "false", "ext_ublock", "ext_ubol", "ext_abp", "ext_devbuild", "env_chromium", "env_edge",
        "env_firefox", "env_legacy", "env_mobile", "env_mv3", "env_safari", "adguard",
    ]

    private let holds: Set<String>

    package init(holds: Set<String>) { self.holds = holds }

    /// Nil when a name is unknown. The caller then keeps the section, as other blockers do.
    func evaluate(_ condition: String) -> Bool? {
        var text = condition[...]
        if text.hasPrefix("("), text.hasSuffix(")") { text = text.dropFirst().dropLast() }
        let words = text.split(separator: " ")
        guard let first = words.first, words.count % 2 == 1, var result = value(first) else { return nil }
        for index in stride(from: 1, to: words.count, by: 2) {
            guard let next = value(words[index + 1]) else { return nil }
            switch words[index] {
            case "&&": result = result && next
            case "||": result = result || next
            default: return nil
            }
        }
        return result
    }

    private func value(_ word: Substring) -> Bool? {
        let negated = word.hasPrefix("!")
        let name = String(negated ? word.dropFirst() : word)
        guard Self.known.contains(name) || name.hasPrefix("cap_") || name.hasPrefix("adguard_") else {
            return nil
        }
        return holds.contains(name) != negated
    }
}

/// Follows `!#if`, `!#else`, `!#endif` and `!#include`.
package enum FilterPreprocessor {
    /// The included files that the environment keeps, by path from the folder of the main file.
    /// The files that are already in `list` are searched for more.
    package static func includes(of list: FilterList, in environment: FilterEnvironment) -> [String] {
        var found: [String] = []
        visit(list, environment, missing: { _ in }, include: { found.append($0) }, line: { _, _ in })
        return found
    }

    /// Calls `line` for every kept line that is not a directive, with the path of its file.
    static func visit(
        _ list: FilterList,
        _ environment: FilterEnvironment,
        missing: (String) -> Void,
        include: (String) -> Void = { _ in },
        line: (String?, Range<Int>) -> Void
    ) {
        var visited: Set<String> = []
        visit(nil, list, environment, &visited, missing, include, line)
    }

    private static func visit(
        _ path: String?,
        _ list: FilterList,
        _ environment: FilterEnvironment,
        _ visited: inout Set<String>,
        _ missing: (String) -> Void,
        _ include: (String) -> Void,
        _ line: (String?, Range<Int>) -> Void
    ) {
        guard let bytes = path == nil ? list.main : list.includes[path!] else { return missing(path!) }
        // True for a section that is dropped. An unknown condition drops neither side.
        var sections: [(dropped: Bool, known: Bool)] = []
        var dropped = false
        for range in LineRanges(bytes) {
            guard range.count > 2, bytes[range.lowerBound] == .character("!"),
                bytes[range.lowerBound + 1] == .character("#")
            else {
                if !dropped { line(path, range) }
                continue
            }
            let words = bytes[range].trimmed.text.split(separator: " ", maxSplits: 1)
            switch words.first {
            case "!#if":
                let kept = words.count > 1 ? environment.evaluate(String(words[1])) : nil
                sections.append((kept == false, kept != nil))
            case "!#else":
                if let last = sections.popLast() {
                    sections.append((last.known && !last.dropped, last.known))
                }
            case "!#endif": _ = sections.popLast()
            case "!#include" where !dropped && words.count > 1:
                guard let target = resolve(words[1], from: path), visited.insert(target).inserted else {
                    continue
                }
                include(target)
                visit(target, list, environment, &visited, missing, include, line)
            default: break
            }
            dropped = sections.contains(where: \.dropped)
        }
    }

    /// Only a file beside or below the one that names it. A list cannot reach another server.
    private static func resolve(_ text: Substring, from path: String?) -> String? {
        guard let target = text.split(separator: " ").first, !target.contains(".."), !target.contains(":"),
            !target.contains("\\"), !target.hasPrefix("/")
        else { return nil }
        let folder = path?.lastIndex(of: "/").map { path![...$0] } ?? ""
        return String(folder) + target
    }
}
