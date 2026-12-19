import DOM
import Foundation
import HTML
import JavaScript
import Networking

extension ScriptPolicy {
    mutating func applyParserPolicy(_ node: Node) {
        if node["name"]?.lowercased() == "referrer", let content = node["content"],
            let referrer = ReferrerPolicy(rawValue: content.trimmingCharacters(in: .whitespaces).lowercased())
        {
            referrerPolicy = referrer
        }
        if node.parent?.tag == "head", node["http-equiv"]?.lowercased() == "content-security-policy",
            let content = node["content"]
        {
            enforce(meta: content)
        }
    }
}

extension ScriptBridge {
    func installDocumentWrites(on documentObject: JSObject) {
        for (name, lineFeed) in [("write", false), ("writeln", true)] {
            documentObject.defineHostFunction(name) { [weak self] arguments in
                try self?.appendParserWrite(arguments, lineFeed: lineFeed)
                return .undefined
            }
        }
    }

    private func appendParserWrite(_ values: [JSValue], lineFeed: Bool) throws {
        guard let parserInsertion else {
            // Async and deferred scripts cannot implicitly open the document.
            guard readyState == .complete else { return }
            throw JSHostException("InvalidStateError", "The parser insertion point is unavailable")
        }
        var source = ""
        let sink = lineFeed ? "Document writeln" : "Document write"
        for value in values {
            source += try trustedTypes.enforce(.html, sink: sink, value: value)
        }
        if lineFeed { source.append("\n") }
        needsLayout = true
        parserInsertion.write(source)
    }
}
