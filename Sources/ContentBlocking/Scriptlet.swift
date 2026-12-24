import Foundation

/// A rule such as `##+js(set-constant, player.ads, false)`: a small program from this browser's library,
/// with arguments from the list.
package struct Scriptlet: Hashable, Sendable {
    /// The name in the library and the arguments.
    let call: [String]

    /// Whether only a list with full trust may use it, because its arguments can do anything.
    var needsTrust: Bool { call[0].hasPrefix("trusted-") }

    /// Text that is equal for rules that do the same.
    var key: String { call.joined(separator: "\u{1}") }

    init(key: String) {
        call = key.split(separator: "\u{1}", omittingEmptySubsequences: false).map(String.init)
    }

    /// Reads `name, argument, …`. Nil when the library has no such scriptlet.
    init?(arguments text: String) {
        var parts = Self.split(text)
        var name = parts.removeFirst()
        if name.hasSuffix(".js") { name.removeLast(3) }
        name = Self.aliases[name] ?? name
        guard Self.names.contains(name) else { return nil }
        // An empty argument at the end is the same as none.
        while parts.last?.isEmpty == true { parts.removeLast() }
        call = [name] + parts
    }

    /// Commas separate arguments, `\,` is a comma, and quotes around a whole argument keep its commas.
    static func split(_ text: String) -> [String] {
        let text = Array(text)
        var parts: [String] = []
        var index = 0
        while true {
            while index < text.count, text[index].isWhitespace { index += 1 }
            if index < text.count, "\"'`".contains(text[index]),
                let end = closingQuote(in: text, from: index)
            {
                let quote = text[index]
                parts.append(
                    String(text[(index + 1)..<end.quote]).replacingOccurrences(
                        of: "\\\(quote)",
                        with: "\(quote)"
                    )
                )
                index = end.next
            } else {
                var part = ""
                while index < text.count, text[index] != "," {
                    if text[index] == "\\", index + 1 < text.count {
                        if text[index + 1] != "," { part.append("\\") }
                        index += 1
                    }
                    part.append(text[index])
                    index += 1
                }
                parts.append(part.trimmingCharacters(in: .whitespaces))
            }
            guard index < text.count else { return parts }
            index += 1
        }
    }

    /// The quote that ends an argument has a comma or the end of the rule after it.
    private static func closingQuote(in text: [Character], from start: Int) -> (quote: Int, next: Int)? {
        var index = start + 1
        while index < text.count {
            if text[index] == "\\" {
                index += 2
                continue
            }
            if text[index] == text[start] {
                let next = text[(index + 1)...].firstIndex { !$0.isWhitespace } ?? text.count
                return next == text.count || text[next] == "," ? (index, next) : nil
            }
            index += 1
        }
        return nil
    }

    /// A program that runs the scriptlets, for a page to evaluate before its own scripts.
    package static func program(for scriptlets: [Scriptlet]) -> String {
        let calls = try? JSONEncoder().encode(scriptlets.map(\.call))
        return ScriptletLibrary.source + "(" + String(decoding: calls ?? Data("[]".utf8), as: UTF8.self) + ")"
    }

    /// The name that marks this program in a page's stack traces.
    package static let sourceName = "browser:scriptlets"

    static let names: Set<String> = [
        "abort-current-script", "abort-on-property-read", "abort-on-property-write", "abort-on-stack-trace",
        "adjust-setInterval", "adjust-setTimeout", "disable-newtab-links", "href-sanitizer", "json-prune",
        "json-prune-fetch-response", "json-prune-xhr-response", "noeval", "noeval-if", "nofab", "nowebrtc",
        "popads-dummy", "popads.net", "prevent-addEventListener", "prevent-bab", "prevent-fetch",
        "prevent-refresh", "prevent-requestAnimationFrame", "prevent-setInterval", "prevent-setTimeout",
        "prevent-window-open", "prevent-xhr", "remove-attr", "remove-class", "remove-cookie",
        "remove-node-text", "set-attr", "set-constant", "set-cookie", "set-local-storage-item",
        "set-session-storage-item", "trusted-prevent-dom-bypass", "trusted-prevent-fetch",
        "trusted-prevent-xhr", "trusted-replace-argument", "trusted-replace-fetch-response",
        "trusted-replace-node-text", "trusted-replace-xhr-response", "trusted-set-attr",
        "trusted-set-constant", "trusted-set-cookie", "trusted-set-local-storage-item",
        "trusted-set-session-storage-item", "trusted-suppress-native-method",
    ]

    private static let aliases: [String: String] = [
        "acis": "abort-current-script", "acs": "abort-current-script",
        "abort-current-inline-script": "abort-current-script",
        "addEventListener-defuser": "prevent-addEventListener", "aeld": "prevent-addEventListener",
        "aopr": "abort-on-property-read", "aopw": "abort-on-property-write", "aost": "abort-on-stack-trace",
        "bab-defuser": "prevent-bab", "nobab": "prevent-bab", "cookie-remover": "remove-cookie",
        "fuckadblock.js-3.2.0": "nofab", "nano-setInterval-booster": "adjust-setInterval",
        "nano-setTimeout-booster": "adjust-setTimeout", "nano-sib": "adjust-setInterval",
        "nano-stb": "adjust-setTimeout", "no-fetch-if": "prevent-fetch",
        "no-requestAnimationFrame-if": "prevent-requestAnimationFrame",
        "no-setInterval-if": "prevent-setInterval", "no-setTimeout-if": "prevent-setTimeout",
        "no-window-open-if": "prevent-window-open", "no-xhr-if": "prevent-xhr",
        "norafif": "prevent-requestAnimationFrame", "nosiif": "prevent-setInterval",
        "nostif": "prevent-setTimeout", "nowoif": "prevent-window-open", "prevent-eval-if": "noeval-if",
        "ra": "remove-attr", "rc": "remove-class", "refresh-defuser": "prevent-refresh",
        "replace-node-text": "trusted-replace-node-text", "rmnt": "remove-node-text",
        "rpnt": "trusted-replace-node-text", "set": "set-constant",
        "setInterval-defuser": "prevent-setInterval",
        "setTimeout-defuser": "prevent-setTimeout", "silent-noeval": "noeval",
        "trusted-rpfr": "trusted-replace-fetch-response", "trusted-rpnt": "trusted-replace-node-text",
        "trusted-set": "trusted-set-constant", "urlskip": "href-sanitizer",
        "window.open-defuser": "prevent-window-open",
    ]
}
