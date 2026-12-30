import CSS
import DOM
import Foundation
import Platform

extension Engine {
    func generatedContent(_ value: String?, on node: Node) -> [GeneratedContent.Item]? {
        generatedContentParsed(value, on: node)?.items
    }

    func generatedContentParsed(_ value: String?, on node: Node) -> GeneratedContent.Parsed? {
        GeneratedContent.parsed(from: value) { name in
            generatedAttributes.insert(name)
            return node[name]
        }
    }

    private func hasResolvableCrossFadeItem(
        _ fade: CSSCrossFade,
        box: Box,
        stack: NativeStackLimit
    ) -> Bool {
        guard stack.hasSpace else { return false }
        for (item, weight) in zip(fade.items, fade.normalizedWeights()) where weight > 0 {
            if item.isColor {
                if parseColor(item.value, currentColor: box.color) != nil { return true }
            } else if let nested = CSSCrossFade.parse(item.value) {
                if hasResolvableCrossFadeItem(nested, box: box, stack: stack) { return true }
            } else if let imageFunction = CSSImageFunction.parse(item.value) {
                let resolved = resolveCSSImageFunction(imageFunction, box: box, images: images)
                if resolved.image != nil || resolved.color != nil { return true }
            } else if let resolved = resolveImageLayer(item.value, box: box, images: images, scale: scale) {
                switch resolved {
                case .image, .gradient: return true
                case .empty: break
                }
            } else if GradientFunctionKind(layer: item.value) != nil {
                return true
            }
        }
        return false
    }

    private func resolveContentImage(_ source: String, for box: Box) -> ResolvedImageLayer {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if let crossFade = CSSCrossFade.parse(trimmed) {
            return hasResolvableCrossFadeItem(crossFade, box: box, stack: NativeStackLimit())
                ? .gradient(trimmed) : .empty
        }
        if let imageFunction = CSSImageFunction.parse(trimmed) {
            let resolved = resolveCSSImageFunction(imageFunction, box: box, images: images)
            if let decoded = resolved.image {
                return .image(decoded)
            }
            if resolved.color != nil {
                return .gradient(trimmed)
            }
            return .empty
        }
        if let resolved = resolveImageLayer(trimmed, box: box, images: images, scale: scale) {
            return resolved
        }
        if GradientFunctionKind(layer: trimmed) != nil {
            return .gradient(trimmed.asciiLowercased)
        }
        return .empty
    }

    /// CSS Generated Content 3 §3.1: single `<image>` on an element replaces its children.
    /// Returns `true` when the element becomes a replaced box displaying that image or gradient.
    func applyElementReplacedContent(to box: Box) -> Bool {
        guard let parsed = generatedContentParsed(box.style["content"], on: box.node),
            parsed.items.count == 1,
            case .image(let source) = parsed.items[0]
        else { return false }
        box.generatedContent = parsed.items
        switch resolveContentImage(source, for: box) {
        case .image(let image):
            box.image = image
            return true
        case .gradient(let gradient):
            box.generatedGradient = gradient
            return true
        case .empty:
            // Preserve the element's normal children when the resource is unavailable.
            return false
        }
    }

    /// Populates a pseudo-element's box with generated text, counters, quotes, and images/gradients.
    func populateGenerated(_ parsed: GeneratedContent.Parsed, on box: Box) {
        let items = parsed.items
        if items.count == 1, case .image(let source) = items[0] {
            box.generatedContent = items
            switch resolveContentImage(source, for: box) {
            case .image(let image):
                box.image = image
            case .gradient(let gradient):
                box.generatedGradient = gradient
            case .empty:
                if let altText = parsed.altText, !altText.isEmpty {
                    addText(altText, to: box)
                    box.generatedContent = items
                }
            }
            return
        }
        guard items.contains(where: { if case .image = $0 { true } else { false } }) else {
            addText(items, to: box)
            return
        }
        box.generatedContent = items
        if box.showsCounter || box.showsQuote { usesCounters = true }
        var children: [Box] = []
        var textBuffer: [GeneratedContent.Item] = []

        func flushText() {
            guard !textBuffer.isEmpty else { return }
            let hasDynamic = textBuffer.contains {
                switch $0 {
                case .counter, .quote: true
                default: false
                }
            }
            let text = textBuffer.map { if case .text(let s) = $0 { s } else { "" } }.joined()
            textBuffer.removeAll(keepingCapacity: true)
            guard hasDynamic || !text.isEmpty else { return }
            let node = Node(tag: "#text", data: text)
            node.parent = box.node
            let child = build(node, parent: box)
            child.isMarkerPart = box.isMarkerPart
            children.append(child)
        }

        for item in items {
            if case .image(let source) = item {
                flushText()
                let resolved = resolveContentImage(source, for: box)
                guard case .empty = resolved else {
                    let node = Node(tag: "#generated")
                    node.parent = box.node
                    var style: ComputedStyle = ["display": "inline"]
                    for key in ["object-fit", "object-position", "image-rendering", "image-orientation"] {
                        if let value = box.style[key] { style[key] = value }
                    }
                    let child = Box(node: node, style: style, parent: box, engine: self, isGenerated: true)
                    switch resolved {
                    case .image(let image): child.image = image
                    case .gradient(let gradient): child.generatedGradient = gradient
                    case .empty: break
                    }
                    child.isMarkerPart = box.isMarkerPart
                    children.append(child)
                    continue
                }
            } else {
                textBuffer.append(item)
            }
        }
        flushText()
        box.children = children
    }

    /// Gives a pseudo-element's box its text. Counters are written once the whole tree exists.
    func addText(_ items: [GeneratedContent.Item], to box: Box) {
        box.generatedContent = items
        let showsCounter = box.showsCounter
        let showsQuote = box.showsQuote
        if showsCounter || showsQuote { usesCounters = true }
        let text = items.map { if case .text(let text) = $0 { text } else { "" } }.joined()
        guard showsCounter || showsQuote || !text.isEmpty else { return }
        let node = Node(tag: "#text", data: text)
        node.parent = box.node
        let child = build(node, parent: box)
        child.isMarkerPart = box.isMarkerPart
        box.children = [child]
    }
}
