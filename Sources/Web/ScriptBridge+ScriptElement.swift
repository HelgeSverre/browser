import DOM
import JavaScript
import Networking

extension ScriptBridge {
    func installScriptPrototype(_ prototype: JSHostInterface) {
        if case .object(let constructor) = prototype.prototype["constructor"] {
            constructor["supports"] = .object(
                context.makeHostFunction("supports", length: 1) { [weak self] arguments in
                    guard let self, let value = arguments.first else {
                        throw JSError.type("Missing script type")
                    }
                    return .boolean(try ScriptKind.Language(rawValue: context.string(value)) != nil)
                }
            )
        }

        func property(
            _ name: String,
            get: @escaping (ScriptBridge, Node) -> JSValue,
            set: @escaping (ScriptBridge, Node, JSValue) throws -> Void
        ) {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return try get(self, scriptElement(receiver))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    try set(self, scriptElement(receiver), value)
                    needsLayout = true
                }
            )
        }

        for key in ["async", "defer", "noModule"] {
            let attribute = key.asciiLowercased
            property(
                key,
                get: { _, node in .boolean((key == "async" && node.forceAsync) || node[attribute] != nil) },
                set: { _, node, value in
                    if key == "async" { node.forceAsync = false }
                    if value.isTruthy {
                        node.setAttribute(attribute, value: "")
                    } else {
                        node.removeAttribute(attribute)
                    }
                }
            )
        }

        for key in [
            "src", "type", "integrity", "charset", "event", "htmlFor", "crossOrigin", "referrerPolicy",
            "fetchPriority",
        ] {
            let attribute = key == "htmlFor" ? "for" : key.asciiLowercased
            property(
                key,
                get: { bridge, node in
                    let raw = node[attribute]
                    switch key {
                    case "src":
                        guard let raw else { return .string("") }
                        let url = URLRecord.parse(raw, base: bridge.scriptBaseURL(for: node))
                        return .string(url?.href ?? raw)
                    case "crossOrigin":
                        guard let raw else { return .null }
                        return .string(
                            raw.asciiLowercased == "use-credentials" ? "use-credentials" : "anonymous"
                        )
                    case "referrerPolicy":
                        return .string(ReferrerPolicy(rawValue: raw?.asciiLowercased ?? "")?.rawValue ?? "")
                    case "fetchPriority":
                        let keyword = raw?.asciiLowercased ?? ""
                        return .string(keyword == "high" || keyword == "low" ? keyword : "auto")
                    default: return .string(raw ?? "")
                    }
                },
                set: { bridge, node, value in
                    switch (key, value) {
                    case ("crossOrigin", .null), ("crossOrigin", .undefined):
                        node.removeAttribute(attribute)
                    default:
                        node.setAttribute(attribute, value: try bridge.context.string(value))
                    }
                }
            )
        }

        let blocking = JSHostSlot("blocking")
        property(
            "blocking",
            get: { bridge, node in
                guard case .object(let object) = bridge.wrap(node) else { return .undefined }
                if let list = blocking[object] { return list }
                let list = JSValue.object(
                    bridge.tokenList(for: node, attribute: "blocking", supported: ["render"])
                )
                blocking[object] = list
                return list
            },
            set: { bridge, node, value in
                node.setAttribute("blocking", value: try bridge.context.string(value))
            }
        )

        for key in ["text", "textContent", "innerText"] {
            property(
                key,
                get: { _, node in .string(key == "text" ? node.scriptText : node.textContent) },
                set: { bridge, node, value in
                    let text: String
                    switch (key, value) {
                    case ("textContent", .null), ("textContent", .undefined), ("innerText", .null): text = ""
                    default: text = try bridge.context.string(value)
                    }
                    if key == "innerText" {
                        try node.replaceScriptInnerText(text)
                    } else {
                        node.textContent = text
                    }
                }
            )
        }
    }

    private func scriptElement(_ value: JSValue) throws -> Node {
        let node = try wrappedElement(from: value)
        guard node.htmlInterface == .webHTMLScriptElement else {
            throw JSError.type("Expected an HTMLScriptElement")
        }
        return node
    }

    private func scriptBaseURL(for node: Node) -> URLRecord? {
        guard !node.inTemplateDocument else { return nil }
        return documentBaseURL
    }

    var documentBaseURL: URLRecord? {
        let fallback = URLRecord.parse(location.url.absoluteString)
        guard
            let href = document.descendants.first(where: {
                $0.namespace == .html && $0.tag == "base" && $0["href"] != nil
            })?["href"]
        else { return fallback }
        return URLRecord.parse(href, base: fallback) ?? fallback
    }
}

extension Node {
    /// innerText inserts a br for each line break. A br contributes no script source.
    fileprivate func replaceScriptInnerText(_ text: String) throws {
        let lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        var nodes: [Node] = []
        for (index, line) in lines.enumerated() {
            if index > 0 { nodes.append(Node(tag: "br")) }
            if !line.isEmpty { nodes.append(Node(tag: "#text", data: String(line))) }
        }
        try insertChildren(nodes, replacingAll: true)
    }
}
