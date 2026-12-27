import CSS
import DOM
import Foundation

/// CSS Overflow 4 §5.4. Counts the lines of a block formatting context, and ends the last one that
/// shows with an ellipsis if more content follows. The height of every block around it ends there.
final class LineClamp {
    private let count: Int
    private var lines = 0
    /// Whether the block formatting context goes on after the last line that shows.
    private(set) var hasMore = false
    /// The end of that line in the content box of its container.
    private(set) var bottom = 0.0
    private var restore: (() -> Void)?

    init(count: Int) { self.count = count }

    var isReached: Bool { lines >= count }
    var isAtLastLine: Bool { lines + 1 == count }

    /// `restore` removes the ellipsis if nothing follows.
    func endLine(at bottom: Double, restore: (() -> Void)?) {
        if isReached { hasMore = true }
        lines += 1
        guard lines == count else { return }
        self.bottom = bottom
        self.restore = restore
    }

    func startBlock() { if isReached { hasMore = true } }

    func finish() { if !hasMore { restore?() } }
}

/// The 2009 flexible box model. The Compatibility Standard §3.4 describes it with today's properties.
struct LegacyFlexbox {
    let isInline: Bool
    private let isVertical: Bool
    let lineClamp: Int?

    init?(_ style: ComputedStyle) {
        switch style.displayKind {
        case .webkitBox: isInline = false
        case .webkitInlineBox: isInline = true
        default: return nil
        }
        let orient = style["-webkit-box-orient"]
        isVertical = orient == "vertical" || orient == "block-axis"
        lineClamp = isVertical ? style["-webkit-line-clamp"].flatMap(Int.init) : nil
    }

    /// A box that clamps its lines lays out its content as a block.
    var display: String {
        if lineClamp != nil { return isInline ? "inline-block" : "flow-root" }
        return isInline ? "inline-flex" : "flex"
    }

    static func usedDisplay(_ style: ComputedStyle) -> String {
        guard let display = style["display"] else { return "inline" }
        return display.hasPrefix("-") ? LegacyFlexbox(style)?.display ?? display : display
    }

    func apply(to style: inout ComputedStyle) {
        guard lineClamp == nil else { return }
        style["flex-direction"] = isVertical ? "column" : "row"
        style["flex-wrap"] = "nowrap"
        style["justify-content"] =
            switch style["-webkit-box-pack"] {
            case "center": "center"
            case "end": "flex-end"
            case "justify": "space-between"
            default: "flex-start"
            }
        style["align-items"] =
            switch style["-webkit-box-align"] {
            case "start": "flex-start"
            case "center": "center"
            case "end": "flex-end"
            case "baseline": "baseline"
            default: "stretch"
            }
    }

    /// The properties of an item of this container, which cannot align itself.
    static func applyItem(to style: inout ComputedStyle) {
        style["align-self"] = nil
        let flex = style["-webkit-box-flex"] ?? "0"
        style["flex"] = nil
        style["flex-grow"] = flex
        style["flex-shrink"] = flex
        style["flex-basis"] = "auto"
        style["order"] = style["-webkit-box-ordinal-group"] ?? "1"
    }
}

extension Engine {
    /// Unlike in `display: flex`, adjoining inline children form one anonymous item.
    func wrapInlineChildren(of box: Box) {
        func isInline(_ child: Box) -> Bool {
            child.node.tag == "#text" || child.displayKind == .inline || child.displayKind.isInlinePrefixed
        }
        var result: [Box] = []
        var run: [Box] = []
        func finishRun() {
            defer { run = [] }
            guard run.contains(where: { !$0.outOfFlow && !$0.isCollapsibleWhitespace }) else {
                result += run.filter(\.outOfFlow)
                return
            }
            var style = box.style.inherited
            style["display"] = "block"
            let wrapper = Box(node: Node(tag: "#anonymous-box"), style: style, parent: box, engine: self)
            wrapper.children = run
            result.append(wrapper)
        }
        for child in box.children {
            if isInline(child) || child.outOfFlow, floatSide(of: child) == nil || child.outOfFlow {
                run.append(child)
            } else {
                finishRun()
                result.append(child)
            }
        }
        finishRun()
        box.children = result
    }
}
