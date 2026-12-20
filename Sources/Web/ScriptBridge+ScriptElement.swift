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
                    let node = try scriptElement(receiver)
                    try set(self, node, value)
                    needsLayout = true
                    if name == "text" || name == "innerText" {
                        prepareInsertedScript(node)
                    }
                }
            )
        }

        let kind: WebInterface = .webHTMLScriptElement
        property(
            "src",
            get: { bridge, node in bridge.reflectedURL(node["src"], of: node) },
            set: { bridge, node, value in
                let url = try bridge.trustedTypes.enforce(
                    .scriptURL,
                    sink: "HTMLScriptElement src",
                    value: value
                )
                node.setAttribute("src", value: url)
                bridge.attributeDidChange("src", on: node)
            }
        )
        reflectCrossOrigin(on: prototype, kind: kind)
        reflectReferrerPolicy(on: prototype, kind: kind)
        reflectString("htmlFor", attribute: "for", on: prototype, kind: kind)
        for key in ["type", "integrity", "charset", "event"] {
            reflectString(key, on: prototype, kind: kind)
        }
        for key in ["defer", "noModule"] {
            reflectBoolean(key, on: prototype, kind: kind)
        }
        property(
            "async",
            get: { _, node in .boolean(node.forceAsync || node["async"] != nil) },
            set: { _, node, value in
                node.forceAsync = false
                if value.isTruthy {
                    node.setAttribute("async", value: "")
                } else {
                    node.removeAttribute("async")
                }
            }
        )
        property(
            "fetchPriority",
            get: { _, node in
                let keyword = node["fetchpriority"]?.asciiLowercased ?? ""
                return .string(keyword == "high" || keyword == "low" ? keyword : "auto")
            },
            set: { bridge, node, value in
                node.setAttribute("fetchpriority", value: try bridge.context.string(value))
            }
        )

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

        property(
            "text",
            get: { _, node in .domString(node.domChildTextContent) },
            set: { bridge, node, value in
                node.domTextContent = try bridge.trustedTypes.enforceDOMString(
                    .script,
                    sink: "HTMLScriptElement text",
                    value: value
                )
            }
        )
        property(
            "innerText",
            get: { _, node in .domString(node.domTextContent) },
            set: { bridge, node, value in
                let text = try bridge.trustedTypes.enforce(
                    .script,
                    sink: "HTMLScriptElement innerText",
                    value: value,
                    nullToEmpty: true
                )
                try node.replaceScriptInnerText(text)
            }
        )
    }

    private func scriptElement(_ value: JSValue) throws -> Node {
        let node = try wrappedElement(from: value)
        guard node.htmlInterface == .webHTMLScriptElement else {
            throw JSError.type("Expected an HTMLScriptElement")
        }
        return node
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
        try insertChildren(nodes, at: .replaceAll)
    }
}

extension ScriptBridge {
    /// Use the actual insertion list after fragment expansion and deduplication.
    /// Shadow trees participate in connection, template contents do not.
    func prepareConnectedContent(_ inserted: [Node], in parent: Node) {
        // Adding text to a script can execute it. A newly connected video
        // can select a source before script ever requests its wrapper.
        guard
            parent.tag == "script"
                || inserted.contains(where: { node in
                    node.tag == "script" || node.tag == "video" || node.shadowRoot != nil
                        || node.children.contains(where: { $0.isElement })
                })
        else { return }
        guard parent.root(composed: true).tag == "#document" else { return }
        prepareInsertedScript(parent)
        Node.forEachShadowIncluding(inserted) { node in
            if node.tag == "video", node.namespace == .html { _ = video.element(for: node) }
            prepareInsertedScript(node)
        }
    }

    func prepareInsertedScript(_ node: Node) {
        guard permitsDocumentScripts, node.tag == "script",
            let script = node.prepareScript(in: document, parser: false)
        else { return }
        if case .importMap = script.kind {
            processImportMap(script)
            return
        }
        guard case .classic = script.kind else { return }
        switch script.source {
        case .external(let source):
            // Capture both the URL and fetch settings before later mutations.
            let address = source.isEmpty ? "" : URLRecord.parse(source, base: documentBaseURL)?.href ?? ""
            loader.enqueue(script, element: node, address: address, base: location.url, policy: policy)
        case .inline(let text):
            guard policy.allowsInlineScript(nonce: script.nonce, source: text) else {
                reportHandlerDiagnostic(.scriptPolicyRejected)
                return
            }
            // Insertion runs a classic script synchronously. Preparation has
            // already marked it started, including during nested DOM operations.
            runWithCheckpoint(at: node) {
                do {
                    try evaluate(text, sourceName: documentBaseURL?.href)
                } catch let error as JSSyntaxDiagnostic {
                    reportHandlerDiagnostic(error.unsupported ? .unsupportedScript : .scriptSyntaxFailure)
                } catch {
                    reportException(error)
                }
            }
        }
    }

    func processImportMap(_ script: DocumentScript) {
        guard case .inline(let source) = script.source, let base = documentBaseURL else { return }
        guard policy.allowsInlineScript(nonce: script.nonce, source: source) else {
            reportHandlerDiagnostic(.scriptPolicyRejected)
            return
        }
        do {
            try modules.registerImportMap(source, base: base)
        } catch JSError.syntax {
            reportHandlerDiagnostic(.scriptSyntaxFailure)
        } catch {
            reportException(error)
        }
    }
}
