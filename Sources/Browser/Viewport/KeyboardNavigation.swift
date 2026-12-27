import AppKit
import Carbon.HIToolbox
import Layout
import Web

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
    typealias FocusDirection = FocusTraversal
    enum ScrollCommand { case lineUp, lineDown, pageUp, pageDown, home, end }

    enum Command: Equatable {
        case focus(FocusDirection)
        case back, forward
        case selectAll, copy
        case scroll(ScrollCommand)
    }

    /// Whether `event` is ⌘← or ⌘→, which move to the start or end of a line in text fields and
    /// navigate Back/Forward everywhere else.
    static func isCommandHorizontalArrow(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
            event.modifierFlags.intersection([.control, .option, .command, .shift]) == .command
        else { return false }
        if event.specialKey == .leftArrow || event.specialKey == .rightArrow { return true }
        let key = Int(event.keyCode)
        return key == kVK_LeftArrow || key == kVK_RightArrow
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
            case kVK_LeftArrow: return .back
            case kVK_RightArrow: return .forward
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
}
