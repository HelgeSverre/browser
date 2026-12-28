import DOM
import Foundation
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
                    if name == "text" {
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

        installTokenList("blocking", attribute: "blocking", supported: ["render"], on: prototype) {
            [weak self] in try self?.scriptElement($0)
        }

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
            get: { bridge, node in .domString(bridge.innerText(of: node)) },
            set: { bridge, node, value in try bridge.setInnerText(value, on: node) }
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

extension ScriptBridge {
    private static func mayNeedConnectedPreparation(_ node: Node) -> Bool {
        if node.needsConnectedPrep || node.shadowRoot != nil { return true }
        for child in node.children where child.isElement {
            return true
        }
        return false
    }

    /// Fast path for a single newly connected child whose parent is already connected.
    func prepareSingleConnectedContent(_ child: Node, in parent: Node) {
        guard parent.tag == "script" || Self.mayNeedConnectedPreparation(child) else { return }
        prepareInsertedScript(parent)
        Node.forEachShadowIncluding([child]) { node in
            if node.tag == "video", node.namespace == .html { _ = video.element(for: node) }
            if node.isHTMLDialog, node["open"] != nil { node.recordDialogOpening() }
            prepareInsertedScript(node)
        }
    }

    /// Use the actual insertion list after fragment expansion and deduplication.
    /// Shadow trees participate in connection, template contents do not.
    func prepareConnectedContent(_ inserted: [Node], in parent: Node) {
        // Adding text to a script can execute it. A newly connected video
        // can select a source before script ever requests its wrapper.
        guard parent.isConnected else { return }
        guard parent.tag == "script" || inserted.contains(where: Self.mayNeedConnectedPreparation) else {
            return
        }
        prepareInsertedScript(parent)
        Node.forEachShadowIncluding(inserted) { node in
            if node.tag == "video", node.namespace == .html { _ = video.element(for: node) }
            if node.isHTMLDialog, node["open"] != nil { node.recordDialogOpening() }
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
        if case .module(let credentials) = script.kind {
            // An inline module that a policy stops fires no event.
            if case .inline(let text) = script.source, !allowsInlineScript(text, script, element: node) {
                return
            }
            let base = documentBaseURL.flatMap { URL(string: $0.href) } ?? location.url
            loader.enqueueModule(
                script,
                entry: Result {
                    try modules.prepareEntry(script, at: base, credentials: credentials, policy: policy)
                },
                element: node,
                base: location.url,
                credentials: credentials,
                policy: policy,
                now: timers.now()
            )
            return
        }
        switch script.source {
        case .external(let source):
            // Capture both the URL and fetch settings before later mutations.
            let address = source.isEmpty ? "" : URLRecord.parse(source, base: documentBaseURL)?.href ?? ""
            loader.enqueue(script, element: node, address: address, base: location.url, policy: policy)
        case .inline(let text):
            guard allowsInlineScript(text, script, element: node) else { return }
            // Insertion runs a classic script synchronously. Preparation has
            // already marked it started, including during nested DOM operations.
            runWithCheckpoint(at: node) {
                do {
                    try evaluate(text, sourceName: documentBaseURL?.href, options: script.options)
                } catch let error as JSSyntaxDiagnostic {
                    reportHandlerDiagnostic(error.unsupported ? .unsupportedScript : .scriptSyntaxFailure)
                } catch {
                    reportException(error)
                }
            }
        }
    }

    private func allowsInlineScript(_ text: String, _ script: DocumentScript, element: Node) -> Bool {
        if policy.allowsInlineScript(text, options: script.options) { return true }
        reportHandlerDiagnostic(.scriptPolicyRejected)
        reportInlineViolation(of: "script-src-elem", source: text, options: script.options, element: element)
        return false
    }

    func processImportMap(_ script: DocumentScript) {
        guard case .inline(let source) = script.source, let base = documentBaseURL else { return }
        guard policy.allowsInlineScript(source, options: script.options) else {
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
