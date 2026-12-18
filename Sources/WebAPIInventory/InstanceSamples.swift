import DOM

/// Expressions share a fresh realm. Use detached objects and synchronous factories
/// so each sample works in any order. The probe checks the resulting prototype chain.
enum InstanceSamples {
    static func expressions(worker: Bool) -> [String: String] {
        var samples = [
            "Crypto": "globalThis.crypto",
            "SubtleCrypto": "globalThis.crypto?.subtle",
            "Performance": "globalThis.performance",
            "PerformanceMark": construct("PerformanceMark", "'sample'"),
            "AbortSignal": "(\(construct("AbortController")))?.signal",
            "URL": construct("URL", "'about:blank'"),
            "Request": construct("Request", "'about:blank'"),
            "XMLHttpRequestUpload": "(\(construct("XMLHttpRequest")))?.upload",
            "ReadableStreamDefaultReader": "(\(construct("ReadableStream")))?.getReader?.()",
            "WritableStreamDefaultWriter": "(\(construct("WritableStream")))?.getWriter?.()",
        ]
        for name in [
            "AbortController", "Blob", "DOMException", "DOMRect", "DOMRectReadOnly", "EventTarget",
            "FormData", "Headers", "Response", "TextDecoder", "TextEncoder", "URLSearchParams",
            "XMLHttpRequest",
        ] {
            samples[name] = construct(name)
        }
        samples["XMLHttpRequestEventTarget"] = samples["XMLHttpRequest"]
        samples["PerformanceEntry"] = samples["PerformanceMark"]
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
        // An empty module has only the binary format's magic number and version.
        let module = construct("WebAssembly.Module", "new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0])")
        let instance = construct("WebAssembly.Instance", "module")
        samples["WebAssembly.Module"] = module
        samples["WebAssembly.Instance"] =
            "(() => { const module = \(module); return module && (\(instance)); })()"
        samples["WebAssembly.Memory"] = construct("WebAssembly.Memory", "{initial: 0}")
        samples["WebAssembly.Table"] = construct("WebAssembly.Table", "{element: 'anyfunc', initial: 0}")
        samples["WebAssembly.Global"] = construct("WebAssembly.Global", "{value: 'i32'}")

        var events = ["Event", "CustomEvent", "MessageEvent", "ErrorEvent", "ProgressEvent"]
        if worker {
            samples["WorkerGlobalScope"] = "globalThis"
            samples["DedicatedWorkerGlobalScope"] = "globalThis"
            samples["WorkerNavigator"] = "globalThis.navigator"
            samples["WorkerLocation"] = "globalThis.location"
        } else {
            addWindowSamples(to: &samples)
            events += [
                "UIEvent", "ClipboardEvent", "CompositionEvent", "HashChangeEvent", "InputEvent",
                "KeyboardEvent", "MouseEvent",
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

    private static func addWindowSamples(to samples: inout [String: String]) {
        samples["Window"] = "globalThis"
        samples["Navigator"] = "globalThis.navigator"
        samples["History"] = "globalThis.history"
        samples["Location"] = "globalThis.location"
        samples["Storage"] = "globalThis.localStorage"
        samples["Screen"] = "globalThis.screen"
        samples["ScreenOrientation"] = "globalThis.screen?.orientation"
        samples["CustomElementRegistry"] = "globalThis.customElements"
        samples["MediaQueryList"] = "globalThis.matchMedia?.('all')"
        samples["DataTransfer"] = construct("DataTransfer")
        samples["DOMParser"] = construct("DOMParser")
        for observer in ["MutationObserver", "IntersectionObserver", "ResizeObserver"] {
            samples[observer] = construct(observer, "() => {}")
        }

        let document = "globalThis.document"
        let element = "\(document)?.createElement?.('div')"
        samples["Document"] = document
        samples["DOMImplementation"] = "\(document)?.implementation"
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
        samples["DOMTokenList"] = "\(element)?.classList"
        samples["DOMStringMap"] = "\(element)?.dataset"
        samples["DOMRectList"] = "\(element)?.getClientRects?.()"
        samples["TreeWalker"] = "\(document)?.createTreeWalker?.(\(document))"
        samples["NodeIterator"] = "\(document)?.createNodeIterator?.(\(document))"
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
        samples["ImageData"] = "\(context)?.createImageData?.(1, 1)"

        samples["CSSStyleDeclaration"] = "\(element)?.style"
        samples["CSSStyleProperties"] = "\(element)?.style"
        samples["StyleSheetList"] = "\(document)?.styleSheets"
        let sheet = construct("CSSStyleSheet")
        samples["StyleSheet"] = sheet
        samples["CSSStyleSheet"] = sheet
        samples["CSSRuleList"] = "(\(sheet))?.cssRules"
        let rule = """
            (() => {
                const sheet = \(sheet);
                sheet?.replaceSync?.('p { & span {} color: red }');
                return sheet?.cssRules?.[0];
            })()
            """
        samples["CSSRule"] = rule
        samples["CSSGroupingRule"] = rule
        samples["CSSStyleRule"] = rule
        samples["CSSNestedDeclarations"] = "\(rule)?.cssRules?.[1]"
    }
}
