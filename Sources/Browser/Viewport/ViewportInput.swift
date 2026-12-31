import AppKit
import Carbon.HIToolbox
import DOM
import Layout
import Web

struct ResizeDrag {
    let documentID: ObjectIdentifier
    let handle: ResizeHandleTarget
    let startPointer: CGPoint
}

/// The native event stays on the main actor while the document decides
/// whether its default action should run.
@MainActor
struct ViewportInput {
    enum Action {
        case visibility(hidden: Bool)
        case key(NSEvent)
        case document(DocumentInput, ViewportSelection.Pointer?)
        case selection(ViewportSelection.Command, documentID: ObjectIdentifier)
        case resize(nodeID: ObjectIdentifier, documentID: ObjectIdentifier, width: Double?, height: Double?)
    }

    let action: Action
    var disposition: Viewport.LinkDisposition?
    var textUpdate: UUID?

    var isMove: Bool {
        if case .document(let input, nil) = action, case .pointer(.move, _, _, _) = input.action {
            return true
        }
        return false
    }

    var isResize: Bool {
        if case .resize = action { return true }
        return false
    }

    func canReplaceResize(_ earlier: ViewportInput) -> Bool {
        guard case .resize(let nodeID, let documentID, _, _) = action,
            case .resize(let earlierNodeID, let earlierDocumentID, _, _) = earlier.action
        else { return false }
        return nodeID == earlierNodeID && documentID == earlierDocumentID
    }

    /// This move, holding the waiting move that it replaces as an earlier sample.
    func replacing(_ earlier: ViewportInput) -> ViewportInput {
        guard case .document(let input, let selection) = action,
            case .pointer(.move, let target, let focus, var mouse) = input.action,
            case .document(let replaced, _) = earlier.action, replaced.documentID == input.documentID,
            case .pointer(.move, _, _, var sample) = replaced.action
        else { return self }
        mouse.mergedMoves = sample.mergedMoves
        sample.mergedMoves = []
        mouse.mergedMoves.append(sample)
        var merged = DocumentInput(
            documentID: input.documentID,
            action: .pointer(.move, target: target, focus: focus, mouse: mouse)
        )
        merged.presentedScroll = input.presentedScroll
        return ViewportInput(action: .document(merged, selection), disposition: disposition)
    }

    var changesFocus: Bool {
        guard case .document(let input, _) = action else { return false }
        return switch input.action {
        case .focus, .pointer(.down, _, _, _): true
        default: false
        }
    }
}

extension Frame {
    /// Cache the pointer in view points and recompute CSS coordinates from
    /// the displayed frame before routing into a child viewport.
    func cssMouse(_ event: MouseEventDetails) -> MouseEventDetails {
        let point = request.zoom.cssPoint(for: CGPoint(x: event.clientX, y: event.clientY))
        var mouse = event
        mouse.clientX = point.x
        mouse.clientY = point.y
        return mouse
    }

    func hit(at point: CGPoint) -> DocumentHitRegion? {
        let cssPoint = request.zoom.cssPoint(for: point)
        return inputRegions.last { $0.contains(cssPoint) }
    }

    func resizeHandle(at point: CGPoint) -> ResizeHandleTarget? {
        let cssPoint = request.zoom.cssPoint(for: point)
        return resizeHandles.last { $0.rect.contains(cssPoint) }
    }

    func documentID(forFocusTarget id: ObjectIdentifier) -> ObjectIdentifier? {
        focusDocuments[id]
    }
}

extension NSEvent {
    /// When the input happened. AppKit counts from startup and gives made-up events a time of zero.
    private var instant: ContinuousClock.Instant? {
        guard timestamp > 0 else { return nil }
        return .now - .seconds(max(0, ProcessInfo.processInfo.systemUptime - timestamp))
    }

    private var webModifiers: DOMEventModifiers {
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
        details.screenX = point.x
        details.screenY = point.y
        details.time = instant
        switch type {
        case .leftMouseDown, .leftMouseUp:
            details.detail = clickCount
        case .otherMouseDown, .otherMouseUp:
            // AppKit numbers the middle button 2 and the side buttons 3 and 4; DOM calls them 1, 3 and 4.
            details.button = buttonNumber == 2 ? 1 : buttonNumber
            details.detail = clickCount
        case .rightMouseDown, .rightMouseUp:
            details.button = 2
            details.detail = clickCount
        default: break
        }
        switch type {
        case .leftMouseDown, .leftMouseDragged: details.buttons = 1
        case .rightMouseDown, .rightMouseDragged: details.buttons = 2
        case .otherMouseDown, .otherMouseDragged:
            details.buttons = buttonNumber == 3 ? 8 : buttonNumber == 4 ? 16 : 4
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
            default: (characters == "" && modifierFlags.contains(.option) ? "Dead" : characters ?? "", "")
            }
        var details = KeyboardEventDetails(key: names.0, code: names.1)
        details.isRepeat = isARepeat
        details.time = instant
        details.modifiers = webModifiers
        return details
    }
}

extension NSCursor {
    @MainActor private static let invisible = NSCursor(
        image: NSImage(size: CGSize(width: 1, height: 1), flipped: false) { _ in true },
        hotSpot: .zero
    )
    @MainActor private static let help = symbolCursor("questionmark.circle")
    @MainActor private static let progress = symbolCursor("cursorarrow.rays")
    @MainActor private static let wait = symbolCursor("hourglass")
    @MainActor private static let move = symbolCursor("arrow.up.and.down.and.arrow.left.and.right")

    @MainActor
    private static func symbolCursor(_ name: String) -> NSCursor {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
            return .arrow
        }
        return NSCursor(image: image, hotSpot: CGPoint(x: image.size.width / 2, y: image.size.height / 2))
    }

    @MainActor
    static func forCSS(_ value: String?) -> NSCursor {
        switch value {
        case "none": return .invisible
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
        case "help": return .help
        case "progress": return .progress
        case "wait": return .wait
        case "move", "all-scroll": return .move
        case "zoom-in": return .zoomIn
        case "zoom-out": return .zoomOut
        case "ew-resize", "col-resize": return .columnResize
        case "ns-resize", "row-resize": return .rowResize
        case "e-resize": return .columnResize(directions: .right)
        case "w-resize": return .columnResize(directions: .left)
        case "n-resize": return .rowResize(directions: .up)
        case "s-resize": return .rowResize(directions: .down)
        case "ne-resize": return .frameResize(position: .topRight, directions: .outward)
        case "nw-resize": return .frameResize(position: .topLeft, directions: .outward)
        case "se-resize": return .frameResize(position: .bottomRight, directions: .outward)
        case "sw-resize": return .frameResize(position: .bottomLeft, directions: .outward)
        case "nesw-resize": return .frameResize(position: .topRight, directions: .all)
        case "nwse-resize": return .frameResize(position: .topLeft, directions: .all)
        default: return .arrow
        }
    }
}
