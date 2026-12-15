import CoreGraphics
import DOM

/// One position in sequential keyboard navigation. Rectangles are expressed
/// in viewport CSS pixels, including portions that are currently off screen.
public struct FocusTarget: Sendable, Identifiable, Equatable {
    public let id: ObjectIdentifier
    public let href: String?
    public let rects: [CGRect]
    public let tabIndex: Int?
    public let documentOrder: Int

    public init(id: ObjectIdentifier, href: String?, rects: [CGRect], tabIndex: Int?, documentOrder: Int) {
        self.id = id
        self.href = href
        self.rects = rects
        self.tabIndex = tabIndex
        self.documentOrder = documentOrder
    }
}

/// Keep inline fragments associated with the element, even when multiple
/// links have the same destination or the line breaks change on resize.
struct InteractionGeometry {
    private var fragments: [ObjectIdentifier: [CGRect]] = [:]
    private var rendered: [ObjectIdentifier: CGRect] = [:]
    private var paintOrder: [ObjectIdentifier] = []

    mutating func record(_ node: Node, bounds: CGRect) {
        guard node.canReceiveInteraction else { return }
        let id = ObjectIdentifier(node)
        if rendered.updateValue(bounds, forKey: id) == nil { paintOrder.append(id) }
    }

    mutating func record(_ node: Node, fragment: CGRect) {
        guard !fragment.isEmpty else { return }
        let id = ObjectIdentifier(node)
        if let last = fragments[id]?.last, last.minY == fragment.minY,
            last.height == fragment.height, last.maxX >= fragment.minX, fragment.maxX >= last.minX
        {
            fragments[id]!.removeLast()
            fragments[id]!.append(last.union(fragment))
        } else {
            fragments[id, default: []].append(fragment)
        }
    }

    func apply(to result: inout LayoutResult, document: Node) {
        guard !rendered.isEmpty else { return }
        var links: [ObjectIdentifier: (String, [CGRect])] = [:]
        for (order, node) in document.descendants.enumerated() {
            let id = ObjectIdentifier(node)
            guard let frame = rendered[id], !node.excludedFromInteraction else { continue }
            let rects = frame.isEmpty ? fragments[id] ?? [] : [frame]
            guard !rects.isEmpty else { continue }
            let href = node.tag == "a" ? node["href"] : nil
            if let href { links[id] = (href, rects) }
            let tabIndex = node.parsedTabIndex
            guard tabIndex.map({ $0 >= 0 }) ?? node.naturallyFocusable else { continue }
            result.focusTargets.append(
                FocusTarget(id: id, href: href, rects: rects, tabIndex: tabIndex, documentOrder: order))
        }
        for id in paintOrder {
            if let (href, rects) = links[id] {
                for rect in rects { result.links.append((rect, href)) }
            }
        }
        // HTML §6.6.3. Positive tabindex groups come before ordinarily
        // focusable elements. Swift's stable sort preserves tree order in ties.
        result.focusTargets.sort {
            let lhs = $0.tabIndex ?? 0
            let rhs = $1.tabIndex ?? 0
            if lhs == 0 || rhs == 0 { return lhs > rhs }
            return lhs < rhs
        }
    }
}

extension Node {
    var canReceiveInteraction: Bool {
        tag != "#text" && (self["tabindex"] != nil || naturallyFocusable)
    }

    fileprivate var naturallyFocusable: Bool {
        switch tag {
        case "a": return self["href"] != nil
        case "button", "input", "select", "textarea": return true
        case "audio", "video": return self["controls"] != nil
        case "summary":
            return parent?.tag == "details" && parent?.children.first(where: { $0.tag == "summary" }) === self
        default:
            guard let editable = self["contenteditable"]?.lowercased() else { return false }
            return ["", "true", "plaintext-only"].contains(editable)
        }
    }

    /// HTML's integer parser consumes a signed decimal prefix after ASCII whitespace.
    fileprivate var parsedTabIndex: Int? {
        guard let raw = self["tabindex"] else { return nil }
        var input = raw.utf8.drop(while: { [9, 10, 12, 13, 32].contains($0) })
        let sign = input.first == 45 ? -1 : 1
        if input.first == 43 || input.first == 45 { input = input.dropFirst() }
        guard let first = input.first, (48...57).contains(first) else { return nil }
        var value = 0
        for digit in input {
            guard (48...57).contains(digit) else { break }
            value = min(Int(Int32.max), value * 10 + Int(digit - 48))
        }
        return sign * value
    }

    fileprivate var excludedFromInteraction: Bool {
        if tag == "input", self["type"]?.lowercased() == "hidden" { return true }
        let control = ["button", "input", "select", "textarea"].contains(tag)
        if control, self["disabled"] != nil { return true }
        var current: Node? = self
        var previous: Node?
        while let ancestor = current {
            if ancestor["inert"] != nil || ancestor["hidden"] != nil { return true }
            if control, ancestor.tag == "fieldset", ancestor["disabled"] != nil,
                ancestor.children.first(where: { $0.tag == "legend" }) !== previous
            {
                return true
            }
            if ancestor !== self, ancestor.tag == "details", ancestor["open"] == nil,
                ancestor.children.first(where: { $0.tag == "summary" }) !== previous
            {
                return true
            }
            previous = ancestor
            current = ancestor.parent
        }
        return false
    }
}
