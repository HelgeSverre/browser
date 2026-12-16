import AppKit
import Carbon.HIToolbox
import Layout

/// A single scroll range for the input handlers and the post-layout viewport.
struct ScrollRange {
    let viewportHeight: Double
    let contentHeight: Double
    var end: Double { max(0, contentHeight - viewportHeight) }

    func clamped(_ offset: Double) -> Double { min(end, max(0, offset)) }

    func offset(for command: KeyboardNavigation.ScrollCommand, from current: Double) -> Double {
        let line = 40.0
        let page = max(1, viewportHeight - line)
        switch command {
        case .lineUp: return clamped(current - line)
        case .lineDown: return clamped(current + line)
        case .pageUp: return clamped(current - page)
        case .pageDown: return clamped(current + page)
        case .home: return 0
        case .end: return end
        }
    }
}

/// Only the document responder uses these commands. Text fields retain AppKit editing.
enum KeyboardNavigation {
    enum FocusDirection { case forward, backward }
    enum ScrollCommand { case lineUp, lineDown, pageUp, pageDown, home, end }

    enum Command: Equatable {
        case focus(FocusDirection)
        case back, forward
        case selectAll, copy
        case scroll(ScrollCommand)
    }

    static func command(for event: NSEvent) -> Command? {
        let modifiers = event.modifierFlags.intersection([.control, .option, .command, .shift])
        let key = Int(event.keyCode)
        if modifiers == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a": return .selectAll
            case "c": return .copy
            default: break
            }
            switch key {
            case kVK_LeftArrow, kVK_ANSI_LeftBracket: return .back
            case kVK_RightArrow, kVK_ANSI_RightBracket: return .forward
            case kVK_UpArrow: return .scroll(.home)
            case kVK_DownArrow: return .scroll(.end)
            default: return nil
            }
        }
        guard modifiers.isEmpty || modifiers == .shift else { return nil }
        let shifted = modifiers.contains(.shift)
        switch key {
        case kVK_Tab: return .focus(shifted ? .backward : .forward)
        case kVK_Space: return .scroll(shifted ? .pageUp : .pageDown)
        case kVK_PageUp: return .scroll(.pageUp)
        case kVK_PageDown: return .scroll(.pageDown)
        case kVK_Home: return .scroll(.home)
        case kVK_End: return .scroll(.end)
        case kVK_UpArrow: return .scroll(.lineUp)
        case kVK_DownArrow: return .scroll(.lineDown)
        default: return nil
        }
    }

    static func nextTarget(
        after current: ObjectIdentifier?,
        in targets: [FocusTarget],
        direction: FocusDirection,
        tree: [FocusTarget] = []
    ) -> FocusTarget? {
        guard let current, let index = targets.firstIndex(where: { $0.id == current }) else {
            // A script or pointer can focus a negative tabindex. Resume in
            // tree order from that point without making it a Tab stop.
            if let current, let start = tree.firstIndex(where: { $0.id == current }) {
                let eligible = Set(targets.map(\.id))
                if direction == .forward {
                    return tree[(start + 1)...].first { eligible.contains($0.id) }
                }
                return tree[..<start].last { eligible.contains($0.id) }
            }
            return direction == .forward ? targets.first : targets.last
        }
        let next = index + (direction == .forward ? 1 : -1)
        return targets.indices.contains(next) ? targets[next] : nil
    }

    /// CSSOM View nearest-edge alignment leaves a target spanning the viewport in place.
    static func revealOffset(for target: FocusTarget, in viewport: CGRect) -> Double {
        let bounds = target.rects.reduce(CGRect.null) { $0.union($1) }
        guard !bounds.isNull else { return 0 }
        let top = bounds.minY - viewport.minY
        let bottom = bounds.maxY - viewport.maxY
        if top < 0, bottom < 0 { return max(top, bottom) }
        if top > 0, bottom > 0 { return min(top, bottom) }
        return 0
    }
}
