import AppKit
import Carbon.HIToolbox
import DOM
import Layout
import Web

/// The native event stays on the main actor while the document decides
/// whether its default action should run.
@MainActor
struct ViewportInput {
    let input: DocumentInput
    var key: NSEvent?
    var disposition: Viewport.LinkDisposition?

    var isMove: Bool {
        if case .pointer(.move, _, _, _) = input.action { return true }
        return false
    }

    var changesFocus: Bool {
        switch input.action {
        case .focus, .pointer(.down, _, _, _): true
        default: false
        }
    }
}

extension Frame {
    func hit(at point: CGPoint) -> HitRegion? {
        let cssPoint = request.zoom.cssPoint(for: point)
        return hitRegions.last { $0.contains(cssPoint) }
    }

    /// Keep the cached pointer in view points so a stationary pointer can be
    /// hit-tested again after zooming. Send the page the displayed frame's coordinates.
    func documentInput(for action: DocumentInput.Action) -> DocumentInput {
        guard case .pointer(let phase, let target, let focus, var mouse) = action else {
            return DocumentInput(documentID: documentID, action: action)
        }
        let point = request.zoom.cssPoint(for: CGPoint(x: mouse.clientX, y: mouse.clientY))
        mouse.clientX = point.x
        mouse.clientY = point.y
        return DocumentInput(
            documentID: documentID,
            action: .pointer(phase, target: target, focus: focus, mouse: mouse)
        )
    }
}

extension NSEvent {
    var webModifiers: DOMEventModifiers {
        var result = DOMEventModifiers()
        result.metaKey = modifierFlags.contains(.command)
        result.ctrlKey = modifierFlags.contains(.control)
        result.altKey = modifierFlags.contains(.option)
        result.shiftKey = modifierFlags.contains(.shift)
        return result
    }

    func mouseDetails(at point: CGPoint) -> MouseEventDetails {
        var details = MouseEventDetails()
        details.modifiers = webModifiers
        details.clientX = point.x
        details.clientY = point.y
        switch type {
        case .leftMouseDown, .leftMouseUp, .otherMouseDown, .otherMouseUp:
            details.button = buttonNumber == 2 ? 1 : 0
            details.detail = clickCount
        default: break
        }
        switch type {
        case .leftMouseDown, .leftMouseDragged: details.buttons = 1
        case .otherMouseDown, .otherMouseDragged: details.buttons = 4
        default: break
        }
        return details
    }

    var keyDetails: KeyboardEventDetails {
        let names: (String, String) =
            switch Int(keyCode) {
            case kVK_Tab: ("Tab", "Tab")
            case kVK_Return: ("Enter", "Enter")
            case kVK_ANSI_KeypadEnter: ("Enter", "NumpadEnter")
            case kVK_Space: (" ", "Space")
            case kVK_Escape: ("Escape", "Escape")
            case kVK_Delete: ("Backspace", "Backspace")
            case kVK_ForwardDelete: ("Delete", "Delete")
            case kVK_Home: ("Home", "Home")
            case kVK_End: ("End", "End")
            case kVK_PageUp: ("PageUp", "PageUp")
            case kVK_PageDown: ("PageDown", "PageDown")
            case kVK_UpArrow: ("ArrowUp", "ArrowUp")
            case kVK_DownArrow: ("ArrowDown", "ArrowDown")
            case kVK_LeftArrow: ("ArrowLeft", "ArrowLeft")
            case kVK_RightArrow: ("ArrowRight", "ArrowRight")
            default: (characters ?? "", "")
            }
        var details = KeyboardEventDetails(key: names.0, code: names.1)
        details.isRepeat = isARepeat
        details.modifiers = webModifiers
        return details
    }
}

extension NSCursor {
    @MainActor
    static func forCSS(_ value: String?) -> NSCursor {
        let keyword = value?.split(separator: ",").last?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch keyword?.lowercased() {
        case "pointer": return .pointingHand
        case "text": return .iBeam
        case "vertical-text": return .iBeamCursorForVerticalLayout
        case "crosshair", "cell": return .crosshair
        case "grab": return .openHand
        case "grabbing": return .closedHand
        case "not-allowed", "no-drop": return .operationNotAllowed
        case "copy": return .dragCopy
        case "alias": return .dragLink
        case "context-menu": return .contextualMenu
        case "zoom-in": return .zoomIn
        case "zoom-out": return .zoomOut
        case "ew-resize", "e-resize", "w-resize", "col-resize": return .columnResize
        case "ns-resize", "n-resize", "s-resize", "row-resize": return .rowResize
        default: return .arrow
        }
    }
}
