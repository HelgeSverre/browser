import AppKit
import DOM
import Layout
import Web

/// Selection offsets refer to rendered text and survive layout changes in the same document.
struct ViewportSelection {
    @MainActor static func palette(in appearance: NSAppearance) -> SelectionPalette {
        func components(_ color: NSColor) -> SIMD4<Float>? {
            guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
            return SIMD4(
                Float(rgb.redComponent),
                Float(rgb.greenComponent),
                Float(rgb.blueComponent),
                Float(rgb.alphaComponent)
            )
        }

        let fallback = SelectionPalette.fallback
        var palette = fallback
        appearance.performAsCurrentDrawingAppearance {
            palette = SelectionPalette(
                foreground: components(.selectedTextColor) ?? fallback.foreground,
                background: components(.selectedTextBackgroundColor) ?? fallback.background
            )
        }
        return palette
    }

    enum Pointer: Sendable {
        case down(point: CGPoint, scroll: Double)
        case drag(point: CGPoint, scroll: Double)
        case up(point: CGPoint, scroll: Double)
        case cancel
    }

    enum Command {
        case selectAll
        case copy
    }

    private var selection: TextSelection?
    private var granularity: TextGranularity = .character
    private var press: Press?

    // A single click leaves a caret for Shift-click, but nothing to paint or copy.
    var range: TextSelection? {
        get { selection?.isCollapsed == false ? selection : nil }
        set {
            selection = newValue
            granularity = .character
        }
    }

    struct Press {
        let initial: TextSelection
        let target: ObjectIdentifier?
        let granularity: TextGranularity
        var established = false

        func extending(to hit: TextSelection) -> TextSelection {
            if hit.anchor < initial.anchor { return TextSelection(anchor: initial.focus, focus: hit.anchor) }
            if hit.focus > initial.focus { return TextSelection(anchor: initial.anchor, focus: hit.focus) }
            return initial
        }
    }

    enum Change {
        case begin(Press?, TextSelection?)
        case extend(TextSelection)
        case finish(TextSelection?)
    }

    func change(
        for pointer: Pointer,
        in layout: LayoutEngine?,
        input: inout DocumentInput
    ) -> Change? {
        switch pointer {
        case .down(let point, let scroll):
            guard case .pointer(.down, let target, _, let mouse) = input.action else { return nil }
            guard layout?.preventsTextSelection(at: point, scroll: scroll) != true else {
                return .finish(nil)
            }
            let previous = mouse.modifiers.shiftKey && !mouse.modifiers.metaKey ? selection : nil
            let unit: TextGranularity =
                switch mouse.detail {
                case _ where previous != nil: granularity
                case 2: .word
                case 3...: .paragraph
                default: .character
                }
            guard let hit = layout?.textSelection(at: point, scroll: scroll, granularity: unit) else {
                return .begin(nil, nil)
            }
            var initial = hit
            if let previous {
                // On macOS Shift-click moves the nearer edge, keeping the other fixed.
                let anchor =
                    abs(previous.anchor - hit.anchor) < abs(previous.focus - hit.anchor)
                    ? previous.focus : previous.anchor
                initial = TextSelection(anchor: anchor, focus: anchor)
            }
            let press = Press(initial: initial, target: target, granularity: unit)
            let next = press.extending(to: hit)
            if !next.isCollapsed { input.selectionStartTarget = target }
            return .begin(press, next)
        case .drag(let point, let scroll):
            guard let press, let next = range(to: point, scroll: scroll, in: layout),
                next != selection
            else { return nil }
            if !press.established && range == nil { input.selectionStartTarget = press.target }
            return .extend(next)
        case .up(let point, let scroll):
            guard press?.established == true else { return .finish(nil) }
            input.suppressesClick = true
            return .finish(range(to: point, scroll: scroll, in: layout))
        case .cancel:
            return .finish(nil)
        }
    }

    mutating func apply(_ change: Change, canceled: Bool) {
        if canceled {
            press = nil
            return
        }
        switch change {
        case .begin(let start, let next):
            selection = next
            press = start
            granularity = start?.granularity ?? .character
        case .extend(let next):
            selection = next
            press?.established = true
        case .finish(let final):
            if let final { selection = final }
            press = nil
        }
    }

    mutating func endDrag() {
        press = nil
    }

    private func range(to point: CGPoint, scroll: Double, in layout: LayoutEngine?) -> TextSelection? {
        guard let press,
            let hit = layout?.textSelection(
                at: point,
                scroll: scroll,
                granularity: press.granularity,
                extendingFrom: press.initial.anchor
            )
        else { return nil }
        return press.extending(to: hit)
    }
}
