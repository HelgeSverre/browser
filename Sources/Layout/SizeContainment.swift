import CSS

/// CSS Containment 2 §3.1 and CSS Containment 3 §2.1. The axes in which a box ignores its contents
/// when it takes its size from them.
enum SizeContainment {
    case none, inline, both

    init(style: ComputedStyle, display: String, isGenerated: Bool) {
        let displayKind = Display(display)
        // Tables, their parts and boxes without a principal box have no size containment.
        guard !displayKind.isNone, !displayKind.isContents, !displayKind.isTable, !displayKind.isTablePart
        else {
            self = .none
            return
        }
        // CSS Containment 2 §4.1: `content-visibility: hidden` skips contents and applies size containment.
        if !isGenerated && style["content-visibility"]?.asciiLowercased == "hidden" {
            self = .both
            return
        }
        let contained = style["contain"].map { splitWhitespace($0.asciiLowercased) } ?? []
        // Query containers are elements. Generated boxes ignore the property here.
        let container = isGenerated ? .normal : style.containerTypeKind
        if container.isSizeContainer || contained.contains("size") || contained.contains("strict") {
            self = .both
        } else if container == .inlineSize || contained.contains("inline-size") {
            self = .inline
        } else {
            self = .none
        }
    }
}

extension Box {
    /// CSS Containment 2 §4.1. Whether this box skips layout, painting, and hit-testing of its contents.
    var skipsContents: Bool {
        let kind = displayKind
        return !isGenerated && !kind.isNone && !kind.isContents && !kind.isTable && !kind.isTablePart
            && self["content-visibility"].asciiLowercased == "hidden"
    }

    /// CSS Sizing 4 §6.1. The size that the style gives in place of the contents. A last remembered
    /// size is not kept, so `auto` has no effect.
    fileprivate func containedSize(_ axis: String, logical: String) -> Double? {
        for property in [
            "contain-intrinsic-\(axis)", "contain-intrinsic-\(logical)", "contain-intrinsic-size",
        ]
        where !self[property].isEmpty {
            let values = splitWhitespace(self[property].lowercased()).filter { $0 != "auto" }
            let isSecond = property.hasSuffix("-size") && axis == "height" && values.count > 1
            return length(values.isEmpty ? "" : values[isSecond ? 1 : 0], 0).map { max(0, $0) }
        }
        return nil
    }
}

extension Engine {
    /// The content width of a box that ignores its contents.
    func emptyWidth(of box: Box) -> Double {
        box.containedSize("width", logical: "inline-size")
            ?? (box.isGrid ? emptyGridSize(of: box, axis: .column) : 0)
    }

    /// The content height of a box that ignores its contents.
    func emptyHeight(of box: Box) -> Double {
        box.containedSize("height", logical: "block-size")
            ?? (box.isGrid ? emptyGridSize(of: box, axis: .row) : 0)
    }
}
