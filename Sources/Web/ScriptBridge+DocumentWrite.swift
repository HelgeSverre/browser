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
    /// Markup written to a document since `document.open()`, keyed by wrapper.
    private static let openedSource = JSHostSlot("script-created parser input")

    /// The main document keeps its own `write()`, which targets the parser
    /// insertion point while the parser runs.
    func installDocumentWrites(on documentObject: JSObject) {
        for (name, lineFeed) in [("write", false), ("writeln", true)] {
            documentObject.defineHostFunction(name) { [weak self, weak documentObject] arguments in
                guard let self, let documentObject else { return .undefined }
                try write(arguments, lineFeed: lineFeed, to: .object(documentObject))
                return .undefined
            }
        }
    }

    /// `open()`, `write()`, `writeln()` and `close()` for every document
    /// (HTML §8.4.3 to §8.4.5). Without an incremental parser for a
    /// script-created document, written markup is parsed when it closes.
    func installDocumentStreams(on prototype: JSHostInterface) {
        prototype.method("open", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try openDocument(receiver)
            return receiver
        }
        prototype.method("close", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try closeDocument(receiver)
            return .undefined
        }
        for (name, lineFeed) in [("write", false), ("writeln", true)] {
            prototype.method(name, length: 0) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                try write(arguments, lineFeed: lineFeed, to: receiver)
                return .undefined
            }
        }
    }

    private func streamDocument(_ receiver: JSValue) throws -> (Node, JSObject) {
        let owner = try wrappedParent(receiver, as: .document)
        guard case .object(let object) = receiver else { throw JSError.type("Expected a Document") }
        guard owner.isHTMLDocument else {
            throw JSHostException("InvalidStateError", "Cannot open an XML document")
        }
        return (owner, object)
    }

    private func openDocument(_ receiver: JSValue) throws {
        let (owner, object) = try streamDocument(receiver)
        // A running parser keeps its insertion point.
        if owner === document, parserInsertion != nil { return }
        try insertChildren([], into: owner, at: .replaceAll)
        Self.openedSource[object] = .string("")
    }

    private func closeDocument(_ receiver: JSValue) throws {
        let (owner, object) = try streamDocument(receiver)
        guard let buffered = Self.openedSource[object] else { return }
        let source = try context.string(buffered)
        Self.openedSource[object] = nil
        let parsed = HTMLParser.parse(source)
        owner.quirksMode = parsed.quirksMode
        try insertChildren([], into: owner, at: .replaceAll)
        // A document accepts its doctype and element one at a time.
        for child in parsed.children {
            try insertChildren([child], into: owner, at: .before(nil))
        }
    }

    private func write(_ values: [JSValue], lineFeed: Bool, to receiver: JSValue) throws {
        let (owner, object) = try streamDocument(receiver)
        var source = ""
        let sink = lineFeed ? "Document writeln" : "Document write"
        for value in values {
            source += try trustedTypes.enforce(.html, sink: sink, value: value)
        }
        if lineFeed { source.append("\n") }
        if owner === document, let parserInsertion {
            needsLayout = true
            parserInsertion.write(source)
            return
        }
        if Self.openedSource[object] == nil {
            guard owner !== document else {
                // Async and deferred scripts cannot implicitly open the document.
                guard readyState == .complete else { return }
                throw JSHostException("InvalidStateError", "The parser insertion point is unavailable")
            }
            try openDocument(receiver)
        }
        guard let buffered = Self.openedSource[object] else { return }
        Self.openedSource[object] = .string(try context.string(buffered) + source)
    }
}
