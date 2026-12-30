import CSS
import DOM
import JavaScript
import Layout

extension ScriptBridge {
    func timelineLengths(for node: Node?) -> CSSLength {
        CSSLength(
            fontSize: node.map(fontSize(of:)) ?? 16,
            viewport: clientGeometry?.viewport?.size ?? .zero,
            rootFontSize: document.firstElementChild.map(fontSize(of:)) ?? 16
        )
    }

    /// Resolves physical scroll padding for geometry APIs that use a scrollport.
    /// Percentages use that scrollport's size, matching layout's scroll-area calculations.
    func resolvedScrollPadding(
        of node: Node,
        horizontal: Bool,
        scrollportSize: Double
    ) -> (start: Double, end: Double) {
        let style = computedStyle(node, nil)
        let lengths = timelineLengths(for: node)
        func resolve(_ side: String) -> Double {
            let padding = style["scroll-padding-\(side)"] ?? "0px"
            return max(0, lengths.resolve(padding, basis: scrollportSize) ?? 0)
        }
        return horizontal ? (resolve("left"), resolve("right")) : (resolve("top"), resolve("bottom"))
    }

    func installComputedStyle() {
        window.defineHostFunction("getComputedStyle", length: 1) { [weak self] arguments in
            guard let self else { return .undefined }
            guard case .object(let object) = arguments.first,
                let node = nodeWrapperTarget(object), !node.tag.hasPrefix("#")
            else {
                throw JSError.type("getComputedStyle requires an Element")
            }
            if let argument = arguments.dropFirst().first {
                let selector = try context.string(argument)
                if selector.first == ":" {
                    guard let pseudo = ElementSelector.pseudoElementName(selector) else {
                        return .object(computedStyleDeclaration(for: nil))
                    }
                    return .object(computedStyleDeclaration(for: node, pseudo: pseudo))
                }
            }
            return .object(computedStyleDeclaration(for: node))
        }
    }

    /// The computed values for typed access. Unlike the resolved value, a transform stays a list.
    func computedValues(of node: Node) -> ComputedStyleReader {
        let reader = computedStyleReader(for: node, pseudo: nil, usesLayout: false)
        return ComputedStyleReader(
            names: reader.names,
            value: { [weak self, weak node] property in
                if property == "transform", let self, let node, node.isConnected {
                    return computedStyle(node, nil)[property] ?? "none"
                }
                return StyleSheet.isShorthand(property) ? "" : reader.value(property)
            },
            pixels: { [weak self, weak node] value, unit in
                guard let self, let node, !unit.hasPrefix("cq") else { return nil }
                let lengths = CSSLength(
                    fontSize: fontSize(of: node),
                    viewport: clientGeometry?.viewport?.size ?? .zero,
                    rootFontSize: node.flatTreeElementAncestors.last.map(fontSize) ?? 16
                )
                return lengths.resolve(CSSTypedNumber.unit(value, unit).cssText, basis: 0)
            }
        )
    }

    private func computedStyleReader(
        for node: Node?,
        pseudo: String?,
        usesLayout: Bool = true
    ) -> ComputedStyleReader {
        let read = { [weak self, weak node] (property: String) -> String in
            guard let self, let node, node.isConnected else { return "" }
            var style = computedStyle(node, pseudo)
            if property == "transform" || property == "translate",
                pseudo == nil,
                let clientGeometry,
                !clientGeometry.hasCurrentLayout,
                timeline?.activeAnimations(for: node, subtree: false).isEmpty == false
            {
                clientGeometry.ensureLayout()
                style = computedStyle(node, pseudo)
            }
            if let pseudo, ["before", "after", "marker"].contains(pseudo) {
                if property == "content" {
                    guard let content = style[property], content.lowercased() != "normal" else {
                        return pseudo == "marker" ? "normal" : "none"
                    }
                    return GeneratedContent.serialized(content) { node[$0] } ?? content
                }
            }
            return resolvedValue(property, of: node, pseudo: pseudo, style: style, usesLayout: usesLayout)
        }
        let names = { [weak self, weak node] () -> [String] in
            guard let self, let node, node.isConnected else { return [] }
            // Loops over a style read the names once per index, so only the element's own are sorted.
            return CSSResolvedStyle.longhands
                + computedStyle(node, pseudo).customProperties.keys.sorted()
        }
        return ComputedStyleReader(names: names, value: read)
    }

    private func computedStyleDeclaration(for node: Node?, pseudo: String? = nil) -> JSObject {
        let declaration = context.makeHostObject(prototype: styleDeclarationPrototype)
        let reader = computedStyleReader(for: node, pseudo: pseudo)
        let names = reader.names
        declaration.hostState = StyleDeclarationState(.computed(reader))
        declaration.defineLiveProperties(
            indexed: true,
            keys: { names().indices.map(String.init) },
            value: { key in
                guard let index = Int(key), index >= 0, String(index) == key else { return nil }
                let names = names()
                return names.indices.contains(index) ? .string(names[index]) : nil
            }
        )
        return declaration
    }

    /// CSS Display 3 §2.7: floats, absolutely positioned boxes, the root element and the items of a
    /// flex or grid container are block-level.
    private func blockified(_ display: String, of node: Node, style: ComputedStyle) -> String {
        guard display.hasPrefix("inline") || display == "ruby" else { return display }
        let position = style["position"] ?? "static"
        let isBlockLevel =
            position == "absolute" || position == "fixed" || style["float"].map { $0 != "none" } == true
            || node === document.firstElementChild
            || node.flatTreeElementAncestors.dropFirst().first.map {
                let parent = computedStyle($0, nil)["display"] ?? "inline"
                return parent.hasSuffix("flex") || parent.hasSuffix("grid")
            } == true
        guard isBlockLevel else { return display }
        return switch display {
        case "inline", "inline-block": "block"
        case "ruby": "block ruby"
        default: String(display.dropFirst("inline-".count))
        }
    }

    private func resolvedValue(
        _ property: String,
        of node: Node,
        pseudo: String?,
        style: ComputedStyle,
        usesLayout: Bool
    ) -> String {
        let needsContainer =
            style[property].map(isContainerRelative) ?? style.hasContainerRelativeValue
        let containers =
            needsContainer
            ? (clientGeometry?.containerSnapshots(for: node, pseudoElement: pseudo) ?? [])
            : []
        let box = { [weak self] in self?.clientGeometry?.usedBox(for: node, pseudoElement: pseudo) }
        let resolved = CSSResolvedStyle(
            style: style,
            viewport: clientGeometry?.viewport?.size ?? .zero,
            rootFontSize: { [self] in document.firstElementChild.map(fontSize) ?? 16 },
            box: usesLayout ? box : nil,
            containerWidth: containers.first(where: { $0.width != nil })?.width,
            containerHeight: containers.first(where: { $0.height != nil })?.height
        )
        let value = resolved.value(for: property)
        switch property {
        case "display" where pseudo == nil: return blockified(value, of: node, style: style)
        case "aspect-ratio" where pseudo == nil && style["aspect-ratio"] == nil:
            // HTML §15.4.3. The dimension attributes map to the ratio that an `auto` box falls back to.
            guard let ratio = node.dimensionRatio() else { return value }
            return "auto \(cssOMNumber(ratio.width)) / \(cssOMNumber(ratio.height))"
        case "transform", "-webkit-transform":
            // CSSOM resolves a transform list to the matrix it computes to.
            guard value != "none", let matrix = try? DOMMatrixValue(css: value) else { return value }
            return (try? matrix.serialized(number: cssOMNumber)) ?? value
        default: return value
        }
    }

    private func fontSize(of element: Node) -> Double {
        let size = computedStyle(element, nil)["font-size"]
        return size.flatMap(CSSTypedNumber.init(parsing:))?.converted(to: "px", checkpoint: {}) ?? 16
    }
}
