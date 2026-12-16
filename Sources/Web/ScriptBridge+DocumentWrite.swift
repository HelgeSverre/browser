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
        // Charge unfinished tokens again when they are resumed. This also
        // bounds repeated writes into an unterminated attribute or raw text.
        guard parserWriteDepth < 8, remainingParserWrites > 0 else {
            throw JSError.budgetExceeded("Document write limit reached")
        }
        remainingParserWrites -= 1
        parserWriteDepth += 1
        defer { parserWriteDepth -= 1 }
        var source = ""
        for value in values {
            let part = try context.string(value)
            guard part.utf8.count <= remainingParserBytes - source.utf8.count else {
                throw JSError.budgetExceeded("Document write limit reached")
            }
            source += part
        }
        if lineFeed { source.append("\n") }
        let charge = source.utf8.count + parserInsertion.pendingBytes
        guard charge <= remainingParserBytes else {
            throw JSError.budgetExceeded("Document write limit reached")
        }
        remainingParserBytes -= charge
        needsLayout = true
        parserInsertion.write(source)
    }
}
