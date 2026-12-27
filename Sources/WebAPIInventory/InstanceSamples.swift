import DOM

/// Expressions share a fresh realm. Prefer detached objects and synchronous factories.
/// Only the Window callbacks below need an initial paint or history task.
enum InstanceSamples {
    static let windowTasks = """
        const captured = Object.create(null);
        function capture(name, start) {
            try { start(value => captured[name] = () => value); }
            catch (error) { captured[name] = () => { throw error; }; }
        }
        for (const name of ["ResizeObserver", "IntersectionObserver"]) {
            capture(name, save => {
                if (typeof globalThis[name] !== "function") return;
                const observer = new globalThis[name](entries => {
                    observer.disconnect();
                    save(entries[0]);
                });
                observer.observe(document.body);
            });
        }
        capture("popstate", save => {
            addEventListener("popstate", save, {once: true});
            history.pushState(null, "");
            history.back();
        });
        """

    static func expressions(worker: Bool) -> [String: String] {
        var samples = [
            "Crypto": "globalThis.crypto",
            "SubtleCrypto": "globalThis.crypto?.subtle",
            "NavigatorUAData": "globalThis.navigator?.userAgentData",
            "Performance": "globalThis.performance",
            "PerformanceMark": construct("PerformanceMark", "'sample'"),
            "PerformanceMeasure": "globalThis.performance?.measure?.('sample')",
            "File": construct("File", "[], 'sample.txt'"),
            "AbortSignal": "(\(construct("AbortController")))?.signal",
            "URL": construct("URL", "'about:blank'"),
            "Request": construct("Request", "'about:blank'"),
            "XMLHttpRequestUpload": "(\(construct("XMLHttpRequest")))?.upload",
            "ReadableStreamDefaultReader": "(\(construct("ReadableStream")))?.getReader?.()",
            "WritableStreamDefaultWriter": "(\(construct("WritableStream")))?.getWriter?.()",
            "BroadcastChannel": closed("BroadcastChannel", "'sample'"),
            "Worker": closed("Worker", "'sample.js'", using: "terminate"),
            // Close before pending connections start. Fetch also blocks port 1 before any I/O.
            "WebSocket": closed("WebSocket", "'wss://127.0.0.1:1/'"),
        ]
        samples["ImageData"] = construct("ImageData", "1, 1")
        for name in [
            "AbortController", "Blob", "DOMException", "DOMMatrix", "DOMMatrixReadOnly", "DOMPoint",
            "DOMPointReadOnly", "DOMQuad", "DOMRect", "DOMRectReadOnly", "EventTarget",
            "FileReader", "FormData", "Headers", "MessageChannel", "Response", "TextDecoder", "TextEncoder",
            "URLSearchParams", "XMLHttpRequest",
        ] {
            samples[name] = construct(name)
        }
        samples["XMLHttpRequestEventTarget"] = samples["XMLHttpRequest"]
        samples["PerformanceEntry"] = samples["PerformanceMark"]
        samples["MessagePort"] = "(\(construct("MessageChannel")))?.port1"
        let bytes = construct("ReadableStream", "{type: 'bytes', start(c) { controller = c; }}")
        samples["ReadableByteStreamController"] = "(() => { let controller; \(bytes); return controller; })()"
        samples["ReadableStreamBYOBReader"] =
            "(\(construct("ReadableStream", "{type: 'bytes'}")))?.getReader({mode: 'byob'})"
        samples["ReadableStreamBYOBRequest"] = """
            (() => {
                let controller;
                const stream = \(bytes);
                if (!stream) return;
                const reader = stream.getReader({mode: 'byob'});
                reader.read(new Uint8Array(1));
                const request = controller.byobRequest;
                reader.cancel();
                return request;
            })()
            """
        for strategy in ["CountQueuingStrategy", "ByteLengthQueuingStrategy"] {
            samples[strategy] = construct(strategy, "{highWaterMark: 1}")
        }
        for stream in ["ReadableStream", "WritableStream", "TransformStream"] {
            samples[stream] = construct(stream)
            // Streams pass their controller to start synchronously, before any reads or writes.
            let start = construct(stream, "{start(value) { controller = value; }}")
            samples["\(stream)DefaultController"] =
                "(() => { let controller; \(start); return controller; })()"
        }
        for compression in ["CompressionStream", "DecompressionStream"] {
            samples[compression] = construct(compression, "'gzip'")
        }
        // An empty module has only the binary format's magic number and version.
        let module = construct("WebAssembly.Module", "new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0])")
        let instance = construct("WebAssembly.Instance", "module")
        samples["WebAssembly.Module"] = module
        samples["WebAssembly.Instance"] =
            "(() => { const module = \(module); return module && (\(instance)); })()"
        samples["WebAssembly.Memory"] = construct("WebAssembly.Memory", "{initial: 0}")
        samples["WebAssembly.Table"] = construct("WebAssembly.Table", "{element: 'anyfunc', initial: 0}")
        samples["WebAssembly.Global"] = construct("WebAssembly.Global", "{value: 'i32'}")

        var events = ["Event", "CustomEvent", "MessageEvent", "ErrorEvent", "ProgressEvent", "CloseEvent"]
        if worker {
            samples["FileReaderSync"] = construct("FileReaderSync")
            samples["WorkerGlobalScope"] = "globalThis"
            samples["DedicatedWorkerGlobalScope"] = "globalThis"
            samples["WorkerNavigator"] = "globalThis.navigator"
            samples["WorkerLocation"] = "globalThis.location"
        } else {
            addWindowSamples(to: &samples)
            events += [
                "UIEvent", "AnimationEvent", "AnimationPlaybackEvent", "ClipboardEvent",
                "CompositionEvent", "HashChangeEvent", "InputEvent", "KeyboardEvent",
                "MouseEvent", "PointerEvent", "StorageEvent", "SubmitEvent", "TransitionEvent",
            ]
        }
        for event in events {
            samples[event] = construct(event, "'sample'")
        }
        return samples
    }

    private static func construct(_ name: String, _ arguments: String = "") -> String {
        let path = name.split(separator: ".").joined(separator: "?.")
        return "typeof globalThis.\(path) === 'function' ? new \(name)(\(arguments)) : undefined"
    }

    private static func closed(
        _ name: String,
        _ arguments: String = "",
        using method: String = "close"
    ) -> String {
        """
        (() => {
            const instance = \(construct(name, arguments));
            instance?.\(method)?.();
            return instance;
        })()
        """
    }

    private static func addWindowSamples(to samples: inout [String: String]) {
        samples["FormDataEvent"] = construct("FormDataEvent", "'formdata', {formData: new FormData()}")
        samples["ResizeObserverEntry"] = "captured.ResizeObserver?.()"
        samples["ResizeObserverSize"] = "captured.ResizeObserver?.()?.contentBoxSize?.[0]"
        samples["IntersectionObserverEntry"] = "captured.IntersectionObserver?.()"
        samples["PopStateEvent"] = "captured.popstate?.()"
        samples["MutationRecord"] = """
            (() => {
                const observer = \(construct("MutationObserver", "() => {}"));
                if (!observer) return;
                const target = document.createElement('div');
                observer.observe(target, {childList: true});
                target.appendChild(document.createTextNode('a'));
                const record = observer.takeRecords()[0];
                observer.disconnect();
                return record;
            })()
            """
        samples["Window"] = "globalThis"
        samples["Navigator"] = "globalThis.navigator"
        samples["PluginArray"] = "globalThis.navigator?.plugins"
        samples["MimeTypeArray"] = "globalThis.navigator?.mimeTypes"
        samples["Clipboard"] = "globalThis.navigator?.clipboard"
        samples["ClipboardItem"] = construct("ClipboardItem", "{'text/plain': 'sample'}")
        samples["ClipboardChangeEvent"] = construct("ClipboardChangeEvent")
        samples["Selection"] = "globalThis.getSelection?.()"
        samples["UserActivation"] = "globalThis.navigator?.userActivation"
        // A navigation entry inherits Resource Timing without requiring a subresource fetch.
        let navigation = "globalThis.performance?.getEntriesByType?.('navigation')?.[0]"
        samples["PerformanceNavigationTiming"] = navigation
        samples["PerformanceResourceTiming"] = navigation
        samples["History"] = "globalThis.history"
        samples["Location"] = "globalThis.location"
        samples["Storage"] = "globalThis.localStorage"
        samples["Screen"] = "globalThis.screen"
        samples["ScreenOrientation"] = "globalThis.screen?.orientation"
        samples["VisualViewport"] = "globalThis.visualViewport"
        samples["CustomElementRegistry"] = "globalThis.customElements"
        samples["MediaQueryList"] = "globalThis.matchMedia?.('all')"
        samples["DataTransfer"] = construct("DataTransfer")
        samples["DataTransferItemList"] = "(\(construct("DataTransfer")))?.items"
        samples["DataTransferItem"] = """
            (() => {
                const transfer = \(construct("DataTransfer"));
                transfer?.items?.add?.('sample', 'text/plain');
                return transfer?.items?.[0];
            })()
            """
        samples["DOMParser"] = construct("DOMParser")
        samples["Animation"] = construct("Animation")
        samples["RTCPeerConnection"] = closed("RTCPeerConnection")
        let dataChannel = """
            (() => {
                const connection = \(construct("RTCPeerConnection"));
                if (!connection) return;
                const channel = connection.createDataChannel?.('s');
                connection.close?.();
                return channel;
            })()
            """
        samples["RTCDataChannel"] = dataChannel
        samples["RTCSessionDescription"] = construct("RTCSessionDescription", "{type: 'offer', sdp: ''}")
        samples["RTCIceCandidate"] = construct("RTCIceCandidate", "{candidate: '', sdpMid: '0'}")
        samples["RTCPeerConnectionIceEvent"] = construct(
            "RTCPeerConnectionIceEvent",
            "'icecandidate', {candidate: null}"
        )
        samples["RTCPeerConnectionIceErrorEvent"] = construct(
            "RTCPeerConnectionIceErrorEvent",
            "'icecandidateerror', {errorCode: 701}"
        )
        samples["RTCDataChannelEvent"] = """
            (() => {
                const dc = \(dataChannel);
                return dc && (\(construct("RTCDataChannelEvent", "'datachannel', {channel: dc}")));
            })()
            """
        for observer in ["MutationObserver", "IntersectionObserver", "ResizeObserver"] {
            samples[observer] = construct(observer, "() => {}")
        }

        let document = "globalThis.document"
        let element = "\(document)?.createElement?.('div')"
        samples["Document"] = document
        samples["PermissionsPolicy"] = "\(document)?.permissionsPolicy"
        samples["DOMImplementation"] = "\(document)?.implementation"
        let xml = "\(document)?.implementation?.createDocument?.(null, 'root')"
        samples["XMLDocument"] = xml
        samples["CDATASection"] = "\(xml)?.createCDATASection?.('text')"
        samples["ProcessingInstruction"] = "\(xml)?.createProcessingInstruction?.('target', '')"
        samples["DocumentType"] = "\(document)?.doctype"
        samples["DocumentFragment"] = "\(document)?.createDocumentFragment?.()"
        samples["ShadowRoot"] = "\(element)?.attachShadow?.({mode: 'open'})"
        samples["Node"] = document
        samples["Text"] = "\(document)?.createTextNode?.('')"
        samples["CharacterData"] = samples["Text"]
        samples["Comment"] = "\(document)?.createComment?.('')"
        samples["Attr"] = "\(document)?.createAttribute?.('title')"
        samples["NamedNodeMap"] = "\(element)?.attributes"
        samples["NodeList"] = "\(element)?.childNodes"
        samples["HTMLCollection"] = "\(element)?.children"
        samples["DOMTokenList"] = "\(document)?.createElement?.('script')?.blocking ?? \(element)?.classList"
        samples["DOMStringMap"] = "\(element)?.dataset"
        samples["DOMRectList"] = "\(element)?.getClientRects?.()"
        samples["TreeWalker"] = "\(document)?.createTreeWalker?.(\(document))"
        samples["NodeIterator"] = "\(document)?.createNodeIterator?.(\(document))"
        let range = "\(document)?.createRange?.()"
        samples["Range"] = range
        samples["NodeRange"] = range
        samples["AbstractRange"] = range
        samples["StaticRange"] = construct(
            "StaticRange",
            "{startContainer: \(document), startOffset: 0, endContainer: \(document), endOffset: 0}"
        )
        samples["Element"] = "\(document)?.createElementNS?.(null, 'item')"
        let svg = "\(document)?.createElementNS?.('http://www.w3.org/2000/svg', 'a')"
        samples["SVGElement"] = svg
        samples["SVGGraphicsElement"] = svg
        samples["SVGAElement"] = svg
        samples["SVGAnimatedString"] = "\(svg)?.href"
        samples["MathMLElement"] =
            "\(document)?.createElementNS?.('http://www.w3.org/1998/Math/MathML', 'math')"

        // Several tags share an interface. Keep the first in the pinned HTML table.
        for tag in HTMLTag.allCases where samples[tag.webInterface.rawValue] == nil {
            samples[tag.webInterface.rawValue] = "\(document)?.createElement?.('\(tag.rawValue)')"
        }
        samples["HTMLMediaElement"] = samples["HTMLAudioElement"]
        samples["HTMLFormControlsCollection"] = "\(document)?.createElement?.('form')?.elements"
        samples["HTMLOptionsCollection"] = "\(document)?.createElement?.('select')?.options"
        samples["ValidityState"] = "\(document)?.createElement?.('input')?.validity"
        samples["RadioNodeList"] = """
            (() => {
                const form = globalThis.document?.createElement?.('form');
                if (!form) return;
                form.innerHTML = '<input name="a"><input name="a">';
                return form.elements?.namedItem?.('a');
            })()
            """
        let context = "\(document)?.createElement?.('canvas')?.getContext?.('2d')"
        samples["CanvasRenderingContext2D"] = context

        samples["CSSStyleDeclaration"] = "\(element)?.style"
        samples["CSSStyleProperties"] = "\(element)?.style"
        samples["StyleSheetList"] = "\(document)?.styleSheets"
        let sheet = construct("CSSStyleSheet")
        samples["StyleSheet"] = sheet
        samples["CSSStyleSheet"] = sheet
        samples["CSSRuleList"] = "(\(sheet))?.cssRules"
        func firstRule(_ css: String) -> String {
            """
            (() => {
                const sheet = \(sheet);
                sheet?.replaceSync?.('\(css)');
                return sheet?.cssRules?.[0];
            })()
            """
        }
        let rule = firstRule("p { & span {} color: red }")
        samples["CSSRule"] = rule
        samples["CSSGroupingRule"] = rule
        samples["CSSStyleRule"] = rule
        samples["CSSNestedDeclarations"] = "\(rule)?.cssRules?.[1]"
        let media = firstRule("@media all { p { color: blue } }")
        samples["CSSConditionRule"] = media
        samples["CSSMediaRule"] = media
        samples["MediaList"] = "\(media)?.media"
        let keyframes = firstRule("@keyframes k { from { opacity: 0 } }")
        samples["CSSKeyframesRule"] = keyframes
        samples["CSSKeyframeRule"] = "\(keyframes)?.cssRules?.[0]"
        samples["CSSScopeRule"] = firstRule("@scope (.a) to (.b) { p { color: red } }")
        samples["CSSNamespaceRule"] = firstRule("@namespace svg url(\"http://www.w3.org/2000/svg\");")

        samples["FontFaceSetLoadEvent"] = construct("FontFaceSetLoadEvent", "'loadingdone'")
        samples["XPathEvaluator"] = construct("XPathEvaluator")
        samples["XPathExpression"] = "(\(construct("XPathEvaluator")))?.createExpression?.('/')"
        samples["CaretPosition"] = """
            (() => {
                const body = globalThis.document?.body;
                if (!body) return;
                const p = document.createElement('p');
                p.textContent = 'a';
                body.appendChild(p);
                const rect = p.getBoundingClientRect();
                const caret = document.caretPositionFromPoint?.(rect.left + 1, rect.top + 1);
                p.remove();
                return caret;
            })()
            """
        let rtcError = construct("RTCError", "{ errorDetail: 'dtls-failure' }")
        samples["RTCError"] = rtcError
        samples["RTCErrorEvent"] = construct("RTCErrorEvent", "'error', { error: \(rtcError) }")
    }
}
