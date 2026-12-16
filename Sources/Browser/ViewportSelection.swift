import AppKit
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

    var range: TextSelection?
    private var press: Press?

    private struct Press {
        let initial: TextSelection
        let target: ObjectIdentifier?
        var established = false
    }

    enum Change {
        case begin(TextSelection?, target: ObjectIdentifier?)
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
            guard layout?.preventsTextSelection(at: point, scroll: scroll) != true else {
                return .finish(nil)
            }
            let initial = layout?.textSelection(at: point, scroll: scroll)
            guard case .pointer(.down, let target, _, _) = input.action else { return nil }
            if let initial, !initial.isCollapsed { input.selectionStartTarget = target }
            return .begin(initial, target: target)
        case .drag(let point, let scroll):
            guard let press, let next = range(to: point, scroll: scroll, in: layout),
                press.established || next != press.initial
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
        case .begin(let initial, let target):
            range = initial.flatMap { $0.isCollapsed ? nil : $0 }
            press = initial.map { Press(initial: $0, target: target) }
        case .extend(let next):
            range = next.isCollapsed ? nil : next
            press?.established = true
        case .finish(let final):
            if let final { range = final.isCollapsed ? nil : final }
            press = nil
        }
    }

    mutating func endDrag() {
        press = nil
    }

    private func range(to point: CGPoint, scroll: Double, in layout: LayoutEngine?) -> TextSelection? {
        guard let initial = press?.initial,
            let focus = layout?.textPosition(at: point, scroll: scroll, extendingFrom: initial.anchor)
        else { return nil }
        if focus < initial.anchor { return TextSelection(anchor: initial.focus, focus: focus) }
        if focus > initial.focus { return TextSelection(anchor: initial.anchor, focus: focus) }
        return initial
    }
}
