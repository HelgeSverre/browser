import DOM
import Foundation
import HTML
import JavaScript
import Networking
import Synchronization

/// Shared script-created parser buffers keyed by document node so `open()`,
/// `write()`, and `close()` stay coordinated across same-origin realms.
private final class DocumentWriteBuffers: Sendable {
    private struct Entry: @unchecked Sendable {
        weak var document: Node?
        var source: String
    }

    private let entries = Mutex<[ObjectIdentifier: Entry]>([:])

    func open(_ document: Node) {
        entries.withLock { map in
            prune(&map)
            map[ObjectIdentifier(document)] = Entry(document: document, source: "")
        }
    }

    func isOpen(_ document: Node) -> Bool {
        entries.withLock { $0[ObjectIdentifier(document)]?.document === document }
    }

    func append(_ source: String, to document: Node) {
        entries.withLock { map in
            let id = ObjectIdentifier(document)
            guard var entry = map[id], entry.document === document else { return }
            entry.source.append(source)
            map[id] = entry
        }
    }

    func take(_ document: Node) -> String? {
        entries.withLock { map in
            prune(&map)
            guard let entry = map.removeValue(forKey: ObjectIdentifier(document)),
                entry.document === document
            else { return nil }
            return entry.source
        }
    }

    private func prune(_ map: inout [ObjectIdentifier: Entry]) {
        map = map.filter { $0.value.document != nil }
    }
}

extension ScriptPolicy {
    /// Returns whether the element changed the policy for later requests.
    @discardableResult
    mutating func applyParserPolicy(_ node: Node) -> Bool {
        var changed = false
        if node["name"]?.lowercased() == "referrer", let content = node["content"],
            let referrer = ReferrerPolicy(rawValue: content.trimmingCharacters(in: .whitespaces).lowercased())
        {
            referrerPolicy = referrer
            changed = true
        }
        if node.parent?.tag == "head", node["http-equiv"]?.lowercased() == "content-security-policy",
            let content = node["content"]
        {
            enforce(meta: content)
            changed = true
        }
        return changed
    }
}

extension ScriptBridge {
    private static let openedBuffers = DocumentWriteBuffers()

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

    private func streamDocument(_ receiver: JSValue) throws -> Node {
        let owner = try wrappedParent(receiver, as: .document)
        guard owner.isHTMLDocument else {
            throw JSHostException("InvalidStateError", "Cannot open an XML document")
        }
        return owner
    }

    private func openDocument(_ receiver: JSValue) throws {
        let owner = try streamDocument(receiver)
        // A running parser keeps its insertion point.
        if owner === document, parserInsertion != nil { return }
        try insertChildren([], into: owner, at: .replaceAll)
        Self.openedBuffers.open(owner)
        if let bridge = streamBridge(for: owner) {
            bridge.documentStreamGeneration = UUID()
            bridge.readyState = .loading
            try owner.dispatchEvent(DOMEvent(type: "readystatechange"))
        }
    }

    private func closeDocument(_ receiver: JSValue) throws {
        let owner = try streamDocument(receiver)
        guard let source = Self.openedBuffers.take(owner) else { return }
        let scripting =
            owner === document
            ? permitsDocumentScripts : (frames?.owner(of: owner)?.permitsScripting ?? false)
        let parsed = HTMLParser.parse(source, scriptingEnabled: scripting)
        owner.quirksMode = parsed.quirksMode
        try insertChildren([], into: owner, at: .replaceAll)
        // A document accepts its doctype and element one at a time.
        for child in parsed.children {
            try insertChildren([child], into: owner, at: .before(nil))
        }
        guard let bridge = streamBridge(for: owner) else { return }
        let generation = bridge.documentStreamGeneration
        bridge.timers.queueTask(for: owner) { [weak owner, weak bridge] _ in
            guard let owner, let bridge, !bridge.isClosed, bridge.document === owner,
                bridge.documentStreamGeneration == generation
            else { return }
            bridge.readyState = .interactive
            try owner.dispatchEvent(DOMEvent(type: "readystatechange"))
            try owner.dispatchEvent(DOMEvent(type: "DOMContentLoaded", bubbles: true))
            bridge.readyState = .complete
            try owner.dispatchEvent(DOMEvent(type: "readystatechange"))
            try bridge.windowTarget.dispatchEvent(DOMEvent(type: "load"), targetOverride: owner)
        }
    }

    private func streamBridge(for owner: Node) -> ScriptBridge? {
        if owner === document { return self }
        return frames?.owner(of: owner)?.scripts
    }

    private func write(_ values: [JSValue], lineFeed: Bool, to receiver: JSValue) throws {
        let owner = try streamDocument(receiver)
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
        if !Self.openedBuffers.isOpen(owner) {
            guard owner !== document else {
                // Async and deferred scripts cannot implicitly open the document.
                guard readyState == .complete else { return }
                throw JSHostException("InvalidStateError", "The parser insertion point is unavailable")
            }
            try openDocument(receiver)
        }
        Self.openedBuffers.append(source, to: owner)
    }
}
