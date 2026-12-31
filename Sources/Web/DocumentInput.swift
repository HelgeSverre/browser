import CoreGraphics
import DOM
import Foundation
import Layout
import Networking

/// A link keeps its owning document's base even after passing through enclosing frames.
package struct DocumentLink: Sendable {
    package let href: String
    package let target: String?
    let base: URL
    package var opensWithOpener = false
    /// The document containing the link, which initiates the navigation.
    package var source: URL?
    /// The target names no existing navigable that the document can reach.
    package var opensNewTab = false

    /// Defer URL parsing until a link is hovered or activated.
    package var destination: URL? {
        URLRecord.resolve(href, relativeTo: base)
    }
}

extension MouseEventDetails {
    /// A Command-click or a middle click opens a link in a new tab, whatever the link targets.
    package var opensLinkInNewTab: Bool { modifiers.metaKey || button == 1 }

    /// On macOS a Control-click asks for a context menu, as a right click does.
    var asksForContextMenu: Bool { button == 2 || button == 0 && modifiers.ctrlKey }

    /// The fourth and fifth buttons, X1 and X2 in UI Events, step back and forward in history.
    var historyDelta: Int { button == 3 ? -1 : button == 4 ? 1 : 0 }
}

/// Only identities and input data cross the window/document actor boundary.
package struct DocumentInput: Sendable {
    package enum PointerPhase: Sendable {
        case move, boundary, down, up, cancel
    }

    package enum DragPhase: Sendable {
        case enter, over, leave, drop
    }

    package enum EditingCommand: Sendable {
        case selectAll
        case clipboard(ClipboardAction)
        case mark(String, selected: Range<Int>, replacing: Range<Int>?, continuing: Bool)
        case insert(String, replacing: Range<Int>?, composing: Bool)
        case unmark
    }

    package enum Action: Sendable {
        case pointer(
            PointerPhase,
            target: ObjectIdentifier?,
            focus: ObjectIdentifier?,
            mouse: MouseEventDetails
        )
        case externalDrag(
            DragPhase,
            target: ObjectIdentifier?,
            mouse: MouseEventDetails,
            files: [DataTransfer.FileItem]
        )
        case wheel(target: ObjectIdentifier?, mouse: MouseEventDetails, wheel: WheelEventDetails)
        case focus(ObjectIdentifier?)
        case select(UUID, index: Int?)
        case edit(EditingCommand, target: ObjectIdentifier)
        case copySelection(fallbackText: String)
        case pasteClipboard([DataTransfer.Entry])
        /// A browser-owned menu command for the exact video it identified.
        /// The document revalidates this identity before performing it.
        case fullscreenVideo(ObjectIdentifier)
        /// A command from the context menu of a media element, for the element it named.
        case media(MediaCommand, target: ObjectIdentifier)
        case key(KeyboardEventDetails, down: Bool)
    }

    package let documentID: ObjectIdentifier
    package let action: Action
    /// A compositor scroll can move the pointer target ahead of document paint.
    package var presentedScroll: Double?
    /// The native input manager supplies the default edit after uncanceled keydown.
    package var nativeTextTarget: ObjectIdentifier?
    /// The window handles native Tab traversal itself. Other input hosts
    /// can ask the document to perform it as the default keydown action.
    var tabTraversal: FocusTraversal?
    package var suppressesClick = false
    package var selectionStartTarget: ObjectIdentifier?
    /// Where to save a file that a frame's link leads to. Without one it loads as a document.
    package var downloadFolder: URL?

    package init(documentID: ObjectIdentifier, action: Action) {
        self.documentID = documentID
        self.action = action
    }
}

/// A painted input target translated into the embedding viewport. The owning
/// document remains an opaque identity to the window process.
package struct DocumentHitRegion: Sendable {
    struct Boundary: Sendable {
        let region: HitRegion
        let origin: CGPoint

        func contains(_ point: CGPoint) -> Bool {
            region.contains(CGPoint(x: point.x - origin.x, y: point.y - origin.y))
        }
    }

    package let documentID: ObjectIdentifier
    package let nodeID: ObjectIdentifier?
    package let focusID: ObjectIdentifier?
    package let rect: CGRect
    package let viewportOrigin: CGPoint
    let linkBase: URL?
    let boundary: Boundary?
    let containingFrameBoundaries: [Boundary]
    /// A playing video whose control bar hid takes the pointer's cursor with it.
    var hidesCursor = false

    package var cursor: String { hidesCursor ? "none" : boundary?.region.cursor ?? "auto" }
    package var hasWheelTarget: Bool { boundary?.region.hasWheelTarget == true }
    /// The element whose scroll containers a wheel event moves before its viewport.
    package var wheelTarget: ObjectIdentifier? { hasWheelTarget ? nodeID : nil }
    /// Whether this painted region belongs directly to an HTML video. A later
    /// author overlay can cover it without changing that identity.
    package var isVideo: Bool { boundary?.region.isVideo == true }

    /// Root scrolling translates the boundary of the element, including its
    /// curved clips. The event's client coordinates stay relative to the window.
    package func offset(by dy: Double, clippedTo viewport: CGRect) -> Self? {
        let visible = rect.offsetBy(dx: 0, dy: dy).intersection(viewport)
        guard !visible.isEmpty else { return nil }
        return Self(
            documentID: documentID,
            nodeID: nodeID,
            focusID: focusID,
            rect: visible,
            viewportOrigin: viewportOrigin,
            linkBase: linkBase,
            boundary: boundary.map { Boundary(region: $0.region, origin: CGPoint(x: 0, y: dy)) },
            containingFrameBoundaries: containingFrameBoundaries,
            hidesCursor: hidesCursor
        )
    }

    package var linkDestination: URL? {
        guard let href = boundary?.region.linkHref, let linkBase else { return nil }
        return DocumentLink(href: href, target: nil, base: linkBase).destination
    }

    package func contains(_ point: CGPoint) -> Bool {
        rect.contains(point)
            && (boundary?.contains(point) ?? true)
            && containingFrameBoundaries.allSatisfy { $0.contains(point) }
    }

    package func mouse(_ mouse: MouseEventDetails) -> MouseEventDetails {
        var result = mouse
        result.clientX -= viewportOrigin.x
        result.clientY -= viewportOrigin.y
        return result
    }
}

/// A document viewport is enough to route wheel input; no child DOM object or
/// layout object leaves the web process.
package struct DocumentViewport: Sendable {
    package let documentID: ObjectIdentifier
    package let rect: CGRect

    package func contains(_ point: CGPoint) -> Bool { rect.contains(point) }
}

/// Owns the pointer paths, including the original press while dragging. A
/// snapshot of each path lets us clear state even after a script moves a node.
final class DocumentInteraction {
    private let document: Node
    let focus: DocumentFocus
    var notifyActivation: ((DocumentInput.Action) -> Void)?
    var requestCloseDialog: ((Node) throws -> Void)?
    /// Whether a point of the viewport is in the border box of a dialog.
    var dialogContains: ((Node, CGPoint) -> Bool)?
    /// The page supplies native video-control behavior. Keeping this as a
    /// callback means input dispatch stays independent from media decoding and
    /// still sends the normal composed pointer and click events first.
    var videoControlAction: ((Node, CGPoint) throws -> Bool)?
    var videoControlKey: ((Node, KeyboardEventDetails) throws -> Bool)?
    /// Pointer steps over an element with native controls, at a viewport point.
    /// A press that returns true begins a drag, which then owns the pointer until release.
    var videoControlPointer: ((Node, VideoControlPointer, CGPoint) throws -> Bool)?
    var videoControlDoubleClick: ((Node, CGPoint) throws -> Bool)?
    private weak var videoUnderPointer: Node?
    private weak var videoDrag: Node?
    /// The release that ended a drag has done its work, so its click does no more.
    private var videoDragReleased = false
    /// Browser chrome can offer fullscreen for a directly identified video
    /// without requiring the page to opt into the native `controls` surface.
    var videoFullscreenAction: ((Node) throws -> Bool)?
    /// The page describes what a context menu would be for. Input dispatch only decides whether
    /// the page let the menu open.
    var contextMenuTarget: ((Node, CGPoint) -> ContextMenuTarget?)?
    /// Runs a context menu command on a media element and returns the data it answers with.
    var mediaCommand: ((Node, MediaCommand) throws -> Data?)?
    let rangeInteraction = RangeInteraction()
    private var elements: [ObjectIdentifier: Node]?
    private var hovered: [Node] = []
    private var press: (path: [Node], button: Int, asksForContextMenu: Bool)?
    private var dragCandidate: (source: Node, start: CGPoint)?
    private var drag: DragSession?
    private var keyboardPress: [Node] = []

    private final class DragSession {
        weak var source: Node?
        let dataTransfer: DataTransfer
        weak var currentTarget: Node?
        var dropAllowed = false
        let external: Bool

        init(
            source: Node?,
            dataTransfer: DataTransfer,
            currentTarget: Node? = nil,
            dropAllowed: Bool = false,
            external: Bool
        ) {
            self.source = source
            self.dataTransfer = dataTransfer
            self.currentTarget = currentTarget
            self.dropAllowed = dropAllowed
            self.external = external
        }
    }
    private var pendingChanges: UserActionState = []
    var hasPendingChanges: Bool { !pendingChanges.isEmpty }
    private var selectSession: SelectSession? {
        didSet {
            oldValue?.select.userActionState.remove(.pickerOpen)
            selectSession?.select.userActionState.insert(.pickerOpen)
        }
    }
    private let listBox = ListBoxInteraction()
    private weak var pressedListBox: Node?
    let pointerCapture = PointerCapture()
    private var lastPointerLocation: CGPoint?
    /// Pointer Events §11. A canceled pointerdown suppresses mouse events
    /// other than click and boundary events until release.
    private var suppressesMouse = false
    /// The page canceled the `mousedown` of the side button that is down.
    private var sidePressCanceled = false

    init(document: Node) {
        self.document = document
        focus = DocumentFocus(document: document)
        focus.didChange = { [weak self] in self?.focusDidChange() }
    }

    struct ActivatedLink {
        let href: String
        let target: String
        let opener: Bool
        let referrerPolicy: ReferrerPolicy?
    }

    struct Result {
        var changes: UserActionState = []
        var link: ActivatedLink?
        var canceled = false
        var handledKeyboardActivation = false
        var selectPicker: SelectPicker?
        var clipboardText: String?
        var clipboardEntries: [DataTransfer.Entry] = []
        /// What the host may open a context menu for.
        var contextMenu: ContextMenuTarget?
        /// The PNG that `MediaCommand.captureFrame` answered with.
        var mediaFrame: Data?
        /// The history step a side button asked for: -1 is back, 1 is forward.
        var historyDelta = 0
    }

    private func element(_ id: ObjectIdentifier?) -> Node? {
        guard let id else { return nil }
        if elements == nil {
            elements = document.flatTreeDescendants.reduce(into: [:]) { nodes, node in
                if node.isElement { nodes[ObjectIdentifier(node)] = node }
            }
        }
        return elements?[id]
    }

    func reconcile() {
        elements = nil
        focus.reconcile()
        if let node = hovered.first {
            let path = node.flatTreeElementAncestors
            let current = path.last?.parent === document ? path : []
            set(.hover, from: hovered, to: current)
            hovered = current
        }
        if let press, press.path.first?.flatTreeElementAncestors.last?.parent !== document { releasePress() }
        if let active = drag {
            if let current = active.currentTarget, !isConnected(current) {
                active.currentTarget = nil
                active.dropAllowed = false
            }
            if !active.external, let source = active.source, !isConnected(source) {
                active.dataTransfer.disconnect()
                drag = nil
            }
        }
        if let pending = pointerCapture.pending, !isConnected(pending) { pointerCapture.pending = nil }
        focusDidChange()
    }

    private func dismissDialog(at target: Node?, isInside: (Node) -> Bool) throws {
        if let dialog = document.finishDialogDismissal(at: target, isInside: isInside) {
            try requestCloseDialog?(dialog)
        }
    }

    func handle(_ input: DocumentInput) throws -> Result {
        try handle(
            input.action,
            nativeTextTarget: input.nativeTextTarget,
            suppressesClick: input.suppressesClick,
            selectionStartTarget: input.selectionStartTarget
        )
    }

    func handle(
        _ action: DocumentInput.Action,
        nativeTextTarget: ObjectIdentifier? = nil,
        suppressesClick: Bool = false,
        selectionStartTarget: ObjectIdentifier? = nil
    ) throws -> Result {
        var result = Result()
        switch action {
        case .fullscreenVideo(let id):
            guard let target = element(id), target.namespace == .html, target.tag == "video",
                target.root(composed: true) === document
            else { break }
            // Selecting a browser menu item is trusted user input. The action
            // below still consumes this transient activation through the
            // standard fullscreen request algorithm.
            notifyActivation?(action)
            _ = try videoFullscreenAction?(target)
        case .media(let command, let id):
            // The element is found again by identity, so a command for one that has left the
            // document does nothing. Choosing a menu item is trusted user input.
            guard let target = element(id) else { break }
            if command.isUserChoice { notifyActivation?(action) }
            result.mediaFrame = try mediaCommand?(target, command)
        case .edit(let command, let id):
            guard let field = focus.focused, ObjectIdentifier(field) == id else { break }
            if case .selectAll = command, field.isListBox {
                try listBox.selectAll(in: field, focus: focus)
                break
            }
            if case .clipboard(let action) = command {
                let outcome = try focus.textEditing.performClipboard(action, in: field) {
                    self.focus.isFocusedAndEligible(field)
                }
                result.clipboardEntries = outcome.entries
                result.clipboardText = outcome.entries.first(where: {
                    if case .string("text/plain", _) = $0 { return true }
                    return false
                }).flatMap {
                    if case .string(_, let value) = $0 { return value }
                    return nil
                }
            } else {
                result.clipboardText = try focus.textEditing.perform(command, in: field) {
                    self.focus.isFocusedAndEligible(field)
                }
            }
        case .copySelection(let fallbackText):
            let target = focus.activeElement(in: document) ?? document
            let eventResult = try target.dispatchClipboardTransfer(.copy)
            if !eventResult.allowed {
                result.canceled = true
                result.clipboardEntries = eventResult.entries
                result.clipboardText = eventResult.entries.first(where: {
                    if case .string("text/plain", _) = $0 { return true }
                    return false
                }).flatMap {
                    if case .string(_, let value) = $0 { return value }
                    return nil
                }
            } else if !fallbackText.isEmpty {
                result.clipboardEntries = [.string(type: "text/plain", value: fallbackText)]
                result.clipboardText = fallbackText
            }
        case .pasteClipboard(let entries):
            let target = focus.activeElement(in: document) ?? document
            let eventResult = try target.dispatchClipboardItems(.pasteRich(entries))
            result.canceled = !eventResult.allowed
        case .select(let id, let index):
            guard let session = selectSession, session.picker.id == id else { break }
            selectSession = nil
            guard canPick(session.select) else { break }
            try session.commit(index)
        case .focus(let id):
            releaseKeyboardPress()
            if let id {
                focus.keyboardDidPress()
                if let target = element(id) { focus.focus(target, visible: true) }
            } else {
                focus.focus(nil, visible: false)
            }
        case .key(let details, let down):
            if down, !details.modifiers.metaKey, !details.modifiers.ctrlKey, !details.modifiers.altKey {
                focus.keyboardDidPress()
            }
            let focused = focus.focused
            let target = focused ?? focus.activeElement(in: document) ?? document
            let event = DOMEvent(type: down ? "keydown" : "keyup", bubbles: true, cancelable: true)
            event.composed = true
            var details = details
            if focused?.markedTextRange != nil { details.isComposing = true }
            event.keyboard = details
            if let time = details.time { event.created = time }
            notifyActivation?(action)
            result.canceled = try !target.dispatchEvent(event)
            let pressed = keyboardPress.first
            if !down, details.code == "Space" { releaseKeyboardPress() }
            guard !result.canceled else { break }
            if down, details.key == "Escape", !details.isComposing, !details.isRepeat,
                !details.modifiers.metaKey, !details.modifiers.ctrlKey, !details.modifiers.altKey
            {
                if let popover = document.popoverForCloseRequest {
                    result.handledKeyboardActivation = true
                    popover.hidePopover()
                    break
                }
                if let dialog = document.dialogForCloseRequest {
                    result.handledKeyboardActivation = true
                    try requestCloseDialog?(dialog)
                    break
                }
            }
            if down, let focused, nativeTextTarget == nil || nativeTextTarget == ObjectIdentifier(focused),
                try implicitlySubmit(details, from: focused)
            {
                result.handledKeyboardActivation = true
                break
            }
            if down, let nativeTextTarget {
                guard let focused, ObjectIdentifier(focused) == nativeTextTarget,
                    focus.isFocusedAndEligible(focused),
                    (focused.isTextEntryControl && focused["readonly"] == nil) || focused.isEditable
                else {
                    result.handledKeyboardActivation = true
                    break
                }
                break
            }
            if down, let focused, try handleControlKey(details, on: focused) {
                result.handledKeyboardActivation = true
                break
            }
            if down, let focused, focused.hasNativeVideoControls,
                try videoControlKey?(focused, details) == true
            {
                result.handledKeyboardActivation = true
                break
            }
            if down, !details.modifiers.metaKey, !details.modifiers.ctrlKey,
                ["Space", "Enter", "NumpadEnter", "ArrowUp", "ArrowDown"].contains(details.code),
                let focused, canPick(focused)
            {
                result.handledKeyboardActivation = true
                if !details.isRepeat { result.selectPicker = openPicker(focused) }
                break
            }
            try activateFromKeyboard(details, down: down, target: focused, pressed: pressed, into: &result)
        case .wheel(let id, let mouse, let wheel):
            let target = id.flatMap(element) ?? document.children.first { $0.isElement } ?? document
            var details = mouse
            if details.screenX == 0 && details.screenY == 0 {
                details.screenX = details.clientX
                details.screenY = details.clientY
            }
            let event = DOMEvent(type: "wheel", bubbles: true, cancelable: true)
            event.composed = true
            event.mouse = details
            event.wheel = wheel
            if let time = details.time { event.created = time }
            let hasWheelListener = target.hasEventListenersOnPath(for: event)
            result.canceled = try !target.dispatchEvent(event)
            if !result.canceled && !hasWheelListener {
                let legacy = DOMEvent(type: "mousewheel", bubbles: true, cancelable: true)
                legacy.composed = true
                legacy.mouse = details
                legacy.wheel = wheel
                legacy.created = event.created
                result.canceled = try !target.dispatchEvent(legacy)
            }
        case .externalDrag(let phase, let id, let rawMouse, let files):
            var mouse = rawMouse
            if mouse.screenX == 0 && mouse.screenY == 0 {
                mouse.screenX = mouse.clientX
                mouse.screenY = mouse.clientY
            }
            let target = element(id)
            switch phase {
            case .enter, .over:
                if drag == nil || drag?.external != true {
                    if drag != nil { try finishDrag(mouse: mouse, allowDrop: false) }
                    let store = DataTransfer(dragFiles: files)
                    drag = DragSession(source: nil, dataTransfer: store, external: true)
                } else if !files.isEmpty {
                    drag?.dataTransfer.replaceFiles(files)
                }
                if let active = drag {
                    try updateDragTarget(active, to: target, mouse: mouse)
                    result.canceled = active.dropAllowed
                }
            case .leave:
                if let active = drag, active.external {
                    if let previous = active.currentTarget {
                        try sendDrag(
                            "dragleave",
                            to: previous,
                            mouse: mouse,
                            dataTransfer: active.dataTransfer,
                            cancelable: false
                        )
                    }
                    active.dataTransfer.disconnect()
                    drag = nil
                }
            case .drop:
                if drag == nil || drag?.external != true {
                    if drag != nil { try finishDrag(mouse: mouse, allowDrop: false) }
                    let store = DataTransfer(dragFiles: files)
                    let session = DragSession(source: nil, dataTransfer: store, external: true)
                    drag = session
                    try updateDragTarget(session, to: target, mouse: mouse)
                } else if let active = drag {
                    if !files.isEmpty { active.dataTransfer.replaceFiles(files) }
                    if target !== active.currentTarget {
                        try updateDragTarget(active, to: target, mouse: mouse)
                    }
                }
                if let active = drag {
                    result.canceled = active.dropAllowed
                    try finishDrag(mouse: mouse, allowDrop: true)
                }
            }
        case .pointer(let phase, let id, let focusID, let rawMouse):
            var mouse = rawMouse
            if mouse.screenX == 0 && mouse.screenY == 0 {
                mouse.screenX = mouse.clientX
                mouse.screenY = mouse.clientY
            }
            if phase == .move {
                var sampled = lastPointerLocation
                for index in mouse.mergedMoves.indices {
                    let sample = mouse.mergedMoves[index]
                    if let sampled {
                        mouse.mergedMoves[index].movementX = sample.clientX - sampled.x
                        mouse.mergedMoves[index].movementY = sample.clientY - sampled.y
                    }
                    sampled = CGPoint(x: sample.clientX, y: sample.clientY)
                }
                if let previous = lastPointerLocation {
                    mouse.movementX = mouse.clientX - previous.x
                    mouse.movementY = mouse.clientY - previous.y
                }
                lastPointerLocation = CGPoint(x: mouse.clientX, y: mouse.clientY)
            } else if phase == .down || phase == .up {
                lastPointerLocation = CGPoint(x: mouse.clientX, y: mouse.clientY)
            } else if phase == .cancel {
                lastPointerLocation = nil
            }
            if phase == .down || (phase != .up && phase != .cancel && mouse.buttons != 0) {
                pointerCapture.pressed = true
            }
            try processPendingPointerCapture(mouse: mouse)
            let captured = phase == .move || phase == .up ? rangeInteraction.captured : nil
            let target = pointerCapture.target ?? captured ?? element(id)
            let path = target?.flatTreeElementAncestors ?? []
            let isInsideDialog = { [dialogContains] (dialog: Node) in
                dialogContains?(dialog, CGPoint(x: mouse.clientX, y: mouse.clientY)) ?? true
            }
            if drag == nil, !hovered.elementsEqual(path, by: { $0 === $1 }) {
                try transition(to: path, mouse: mouse)
                result.changes.insert(.hover)
            }
            try followVideoControls(phase, target: target, mouse: mouse)
            switch phase {
            case .move:
                if let active = drag, !active.external {
                    result.canceled = true
                    if mouse.buttons & 1 == 0 {
                        try finishDrag(mouse: mouse, allowDrop: false)
                        break
                    }
                    if let source = active.source {
                        let allowed = try sendDrag(
                            "drag",
                            to: source,
                            mouse: mouse,
                            dataTransfer: active.dataTransfer,
                            cancelable: true
                        )
                        if !allowed {
                            try finishDrag(mouse: mouse, allowDrop: false)
                            break
                        }
                    }
                    try updateDragTarget(active, to: target, mouse: mouse)
                    break
                }
                if let candidate = dragCandidate, mouse.buttons & 1 != 0,
                    hypot(mouse.clientX - candidate.start.x, mouse.clientY - candidate.start.y) >= 4
                {
                    dragCandidate = nil
                    if let started = try startDrag(from: candidate.source, mouse: mouse) {
                        drag = started
                        result.canceled = true
                        if let source = started.source {
                            let allowed = try sendDrag(
                                "drag",
                                to: source,
                                mouse: mouse,
                                dataTransfer: started.dataTransfer,
                                cancelable: true
                            )
                            if !allowed {
                                try finishDrag(mouse: mouse, allowDrop: false)
                                break
                            }
                        }
                        try updateDragTarget(started, to: target, mouse: mouse)
                        break
                    }
                }
                if let target {
                    try sendPointer("pointermove", to: target, mouse: mouse)
                    if !suppressesMouse { try send("mousemove", to: target, mouse: mouse) }
                }
                if mouse.buttons & 1 != 0, let focused = focus.focused {
                    try rangeInteraction.move(to: CGPoint(x: mouse.clientX, y: mouse.clientY))
                    focus.textEditing.point(mouse, in: focused, dragging: true)
                }
            case .boundary:
                break
            case .down:
                releaseKeyboardPress()
                releasePress()
                press = (path, mouse.button, mouse.asksForContextMenu)
                if mouse.button == 0 {
                    set(.active, from: [], to: path)
                    result.changes.insert(.active)
                }
                if target == nil {
                    document.beginLightDismissal(at: nil)
                    document.beginDialogDismissal(at: nil, isInside: isInsideDialog)
                }
                let allowed =
                    try target.map { target in
                        notifyActivation?(action)
                        suppressesMouse = try !sendPointer("pointerdown", to: target, mouse: mouse)
                        document.beginLightDismissal(at: target)
                        document.beginDialogDismissal(at: target, isInside: isInsideDialog)
                        return try suppressesMouse || send("mousedown", to: target, mouse: mouse)
                    } ?? true
                result.canceled = !allowed
                if mouse.historyDelta != 0 { sidePressCanceled = !allowed }
                if allowed, mouse.button == 0 {
                    let field = element(focusID)
                    focus.focusFromPointer(field)
                    if let field, field === focus.focused {
                        try rangeInteraction.begin(
                            at: CGPoint(x: mouse.clientX, y: mouse.clientY),
                            in: field
                        )
                        if field.isListBox, let target, target.tag == "option",
                            !target.optionDisabled, !target.excludedFromInteraction,
                            target.elementAncestors.first(where: { $0.tag == "select" }) === field
                        {
                            pressedListBox = field
                        }
                        focus.textEditing.point(mouse, in: field, dragging: false)
                    }
                    if let target, canPick(target) { result.selectPicker = openPicker(target) }
                    if let source = draggableSource(in: path) {
                        dragCandidate = (source, CGPoint(x: mouse.clientX, y: mouse.clientY))
                    }
                }
                if allowed, mouse.button == 0, !mouse.asksForContextMenu, let target,
                    target.hasNativeVideoControls,
                    try videoControlPointer?(target, .down, CGPoint(x: mouse.clientX, y: mouse.clientY))
                        == true
                {
                    videoDrag = target
                }
                if let target, mouse.asksForContextMenu {
                    var menu = mouse
                    menu.detail = 0
                    let allowed = try sendClick("contextmenu", to: target, mouse: menu, byPointer: true)
                    // The page answers first. Shift opens the menu even when the page cancels.
                    if allowed || mouse.modifiers.shiftKey {
                        result.contextMenu = contextMenuTarget?(
                            target,
                            CGPoint(x: mouse.clientX, y: mouse.clientY)
                        )
                    }
                }
            case .up:
                let original = press
                let list = pressedListBox
                let activeDrag = drag
                releasePress(cancelRange: target == nil)
                if original?.button == 0 { result.changes.insert(.active) }
                if let activeDrag, !activeDrag.external {
                    suppressesMouse = false
                    try finishDrag(mouse: mouse, allowDrop: true)
                    result.canceled = true
                    break
                }
                guard let target else {
                    document.finishLightDismissal(at: nil)
                    if original != nil { try dismissDialog(at: nil, isInside: isInsideDialog) }
                    suppressesMouse = false
                    try releasePointer(mouse: mouse)
                    if !sidePressCanceled { result.historyDelta = mouse.historyDelta }
                    break
                }
                try sendPointer("pointerup", to: target, mouse: mouse)
                document.finishLightDismissal(at: target)
                if original != nil { try dismissDialog(at: target, isInside: isInsideDialog) }
                try releasePointer(mouse: mouse)
                let allowed = try suppressesMouse || send("mouseup", to: target, mouse: mouse)
                suppressesMouse = false
                // The page keeps the button for itself by canceling either mouse event.
                if allowed, !sidePressCanceled { result.historyDelta = mouse.historyDelta }
                try rangeInteraction.commit()
                // When down and up hit different descendants, click their
                // nearest common inclusive ancestor, never an unrelated link.
                // A Control-click asked for a menu, so it is no click.
                if !suppressesClick, let original, original.button == mouse.button,
                    mouse.button != 0 || !original.asksForContextMenu,
                    let common = commonAncestor(of: original.path, and: path),
                    !common.excludedFromInteraction, common.flatTreeElementAncestors.last?.parent === document
                {
                    if let list, let start = original.path.first {
                        if try sendClick("click", to: common, mouse: mouse, byPointer: true), allowed {
                            try listBox.click(
                                from: start,
                                to: target,
                                modifiers: mouse.modifiers,
                                in: list,
                                focus: focus
                            )
                        }
                    } else {
                        let activation = try click(common, mouse: mouse, byPointer: true)
                        let usedVideoControl =
                            try activation.allowed && (common.tag == "video" || common.hasNativeVideoControls)
                            && mouse.button < 2
                            && (videoDragReleased
                                || videoControlAction?(common, CGPoint(x: mouse.clientX, y: mouse.clientY))
                                    == true)
                        if !usedVideoControl { result.link = activation.link }
                    }
                    // UI Events §3.5. The second click of a pair comes before its dblclick.
                    if mouse.button == 0, mouse.detail == 2,
                        try send("dblclick", to: common, mouse: mouse), common.hasNativeVideoControls
                    {
                        _ = try videoControlDoubleClick?(
                            common,
                            CGPoint(x: mouse.clientX, y: mouse.clientY)
                        )
                    }
                }
            case .cancel:
                if press?.button == 0 { result.changes.insert(.active) }
                releasePress()
                if let active = drag, !active.external {
                    try finishDrag(mouse: mouse, allowDrop: false)
                }
                if let target { try sendPointer("pointercancel", to: target, mouse: mouse) }
                try releasePointer(mouse: mouse)
                suppressesMouse = false
            }
        }
        if !result.canceled, let element = element(selectionStartTarget) {
            let event = DOMEvent(type: "selectstart", bubbles: true, cancelable: true)
            result.canceled = try !element.dispatchEvent(event)
        }
        result.changes.formUnion(takePendingChanges())
        return result
    }

    /// The first submit button is the default even if disabled or outside
    /// the form. Only a form with no submit button gets the single-field fallback.
    private func implicitlySubmit(_ key: KeyboardEventDetails, from field: Node) throws -> Bool {
        guard ActivationKey(key.code) == .enter, !key.isComposing,
            !key.modifiers.metaKey, !key.modifiers.altKey, !key.modifiers.ctrlKey,
            field.tag == "input", field.namespace == .html,
            !ActivationKey.enter.activates(field), focus.isFocusedAndEligible(field)
        else { return false }
        // A change listener can update the value, form owner or default button.
        if field.isTextEntryControl { focus.textEditing.commit(field) }
        guard let form = field.formOwner else { return false }
        let controls = form.allFormControls
        if let button = controls.first(where: \.isFormSubmitter) {
            if !button.isDisabledFormControl, !key.isRepeat {
                var mouse = MouseEventDetails()
                mouse.modifiers = key.modifiers
                mouse.time = key.time
                try sendClick("click", to: button, mouse: mouse, byPointer: false)
            }
            return true
        }
        guard field.blocksImplicitSubmission else { return false }
        if !key.isRepeat, !controls.contains(where: { $0 !== field && $0.blocksImplicitSubmission }) {
            document.submitForm?(form, .request(nil))
        }
        return true
    }

    private func handleControlKey(_ key: KeyboardEventDetails, on field: Node) throws -> Bool {
        if field.isRangeInput {
            guard focus.isFocusedAndEligible(field) else { return false }
            return try rangeInteraction.handle(key, in: field)
        }
        if field.isListBox { return try listBox.key(key, in: field, focus: focus) }
        return try focus.textEditing.handle(key, in: field) {
            self.focus.isFocusedAndEligible(field)
        }
    }

    private func canPick(_ select: Node) -> Bool {
        select.isDropDownSelect && focus.isFocusedAndEligible(select)
    }

    func openPicker(_ select: Node) -> SelectPicker? {
        guard !select.options.isEmpty else { return nil }
        let session = SelectSession(select)
        selectSession = session
        return session.picker
    }

    func takePendingChanges() -> UserActionState {
        defer { pendingChanges = [] }
        return pendingChanges.union(document.takeChangedElementStates())
    }

    private func click(_ node: Node, mouse: MouseEventDetails, byPointer: Bool) throws -> (
        allowed: Bool, link: ActivatedLink?
    ) {
        let link = node.flatTreeElementAncestors.first { $0.tag == "a" && $0["href"] != nil }
        let type = mouse.button == 0 ? "click" : "auxclick"
        guard try sendClick(type, to: node, mouse: mouse, byPointer: byPointer) else {
            return (false, nil)
        }
        // Only the primary and the middle button follow a link.
        guard mouse.button < 2, let link, let href = link["href"], !link.excludedFromInteraction,
            link.flatTreeElementAncestors.last?.parent === document
        else { return (true, nil) }
        let relations = (link["rel"] ?? "").asciiLowercased.asciiWhitespaceCollapsed.split(separator: " ")
        let noreferrer = relations.contains("noreferrer")
        let target = link.navigationTarget()
        let named = !["", "_blank"].contains(target.asciiLowercased)
        let activated = ActivatedLink(
            href: href,
            target: target,
            opener: (named || relations.contains("opener")) && !relations.contains("noopener") && !noreferrer,
            referrerPolicy: noreferrer
                ? .noReferrer
                : link["referrerpolicy"].flatMap { ReferrerPolicy(rawValue: $0.asciiLowercased) }
        )
        return (true, activated)
    }

    private func activate(_ node: Node, mouse: MouseEventDetails) throws -> ActivatedLink? {
        try click(node, mouse: mouse, byPointer: false).link
    }

    /// Keeps the native control bar of the video under the pointer informed. A press is
    /// reported later, once the page has had its `mousedown`.
    private func followVideoControls(
        _ phase: DocumentInput.PointerPhase,
        target: Node?,
        mouse: MouseEventDetails
    ) throws {
        guard let videoControlPointer else { return }
        let point = CGPoint(x: mouse.clientX, y: mouse.clientY)
        if phase == .down { videoDragReleased = false }
        if let dragged = videoDrag {
            switch phase {
            case .move:
                _ = try videoControlPointer(dragged, .drag, point)
            case .up, .cancel:
                videoDrag = nil
                videoDragReleased = phase == .up
                _ = try videoControlPointer(dragged, .up, point)
            case .down, .boundary:
                break
            }
            return
        }
        let video = target.flatMap { $0.hasNativeVideoControls ? $0 : nil }
        if let previous = videoUnderPointer, previous !== video || phase == .cancel {
            _ = try videoControlPointer(previous, .leave, point)
        }
        videoUnderPointer = phase == .cancel ? nil : video
        guard let video, phase == .move || phase == .up else { return }
        _ = try videoControlPointer(video, phase == .up ? .up : .hover, point)
    }

    private func releasePress(cancelRange: Bool = true) {
        if cancelRange { rangeInteraction.cancel() }
        pressedListBox = nil
        dragCandidate = nil
        focus.textEditing.endDrag()
        if let press, press.button == 0 { set(.active, from: press.path, to: []) }
        press = nil
    }

    private func releaseKeyboardPress() {
        guard !keyboardPress.isEmpty else { return }
        set(.active, from: keyboardPress, to: [])
        keyboardPress = []
        pendingChanges.insert(.active)
    }

    private func focusDidChange() {
        if focus.focused !== rangeInteraction.captured { rangeInteraction.cancel() }
        listBox.reconcile(focus.focused)
        if focus.focused !== pressedListBox { pressedListBox = nil }
        if focus.focused !== selectSession?.select { selectSession = nil }
        if focus.focused !== keyboardPress.first { releaseKeyboardPress() }
    }

    private enum ActivationKey {
        case enter, space

        init?(_ code: String) {
            switch code {
            case "Enter", "NumpadEnter": self = .enter
            case "Space": self = .space
            default: return nil
            }
        }

        func activates(_ node: Node) -> Bool {
            switch node.tag {
            case "a": return self == .enter && node["href"] != nil
            case "button": return true
            case "summary": return node.isDisclosureSummary
            case "input":
                switch node["type"]?.lowercased() ?? "text" {
                case "button", "submit", "reset", "image": return true
                case "checkbox", "radio": return self == .space
                default: return false
                }
            default: return false
            }
        }
    }

    private func activateFromKeyboard(
        _ details: KeyboardEventDetails,
        down: Bool,
        target: Node?,
        pressed: Node?,
        into result: inout Result
    ) throws {
        guard !details.modifiers.metaKey, !details.modifiers.ctrlKey, !details.modifiers.altKey,
            let key = ActivationKey(details.code), let target, focus.focused === target,
            !target.excludedFromInteraction, key.activates(target)
        else { return }
        let path = target.flatTreeElementAncestors
        guard path.last?.parent === document else { return }
        result.handledKeyboardActivation = true
        // Repeated Space keydowns must not fall through to page scrolling.
        guard !details.isRepeat else { return }
        switch (key, down) {
        case (.space, true):
            set(.active, from: keyboardPress, to: path)
            keyboardPress = path
            result.changes.insert(.active)
            return
        case (.space, false): guard pressed === target else { return }
        case (.enter, true): break
        case (.enter, false): return
        }
        var mouse = MouseEventDetails()
        mouse.modifiers = details.modifiers
        mouse.time = details.time
        result.link = try activate(target, mouse: mouse)
    }

    private func set(_ state: UserActionState, from old: [Node], to new: [Node]) {
        for node in old { node.userActionState.remove(state) }
        for node in new { node.userActionState.insert(state) }
    }

    private func commonAncestor(of old: [Node], and new: [Node]) -> Node? {
        var common: Node?
        for (a, b) in zip(old.reversed(), new.reversed()) {
            guard a === b else { break }
            common = a
        }
        return common
    }

    private func isConnected(_ node: Node) -> Bool { node.root(composed: true) === document }

    /// Pointer Events §10.2. Runs before each pointer event and after release.
    private func processPendingPointerCapture(mouse: MouseEventDetails) throws {
        if let pending = pointerCapture.pending, !isConnected(pending) { pointerCapture.pending = nil }
        let old = pointerCapture.target
        let new = pointerCapture.pending
        guard old !== new else { return }
        // Update first, so a listener that changes capture sees current state.
        pointerCapture.target = new
        if let old {
            try sendPointer("lostpointercapture", to: isConnected(old) ? old : document, mouse: mouse)
        }
        if let new { try sendPointer("gotpointercapture", to: new, mouse: mouse) }
    }

    /// §10.3. Releasing the buttons or canceling the pointer ends its capture.
    private func releasePointer(mouse: MouseEventDetails) throws {
        pointerCapture.pressed = false
        pointerCapture.pending = nil
        try processPendingPointerCapture(mouse: mouse)
    }

    private func transition(to path: [Node], mouse: MouseEventDetails) throws {
        let previous = hovered
        let common = commonAncestor(of: previous, and: path)
        hovered = path
        set(.hover, from: previous, to: path)
        var boundary = mouse
        boundary.detail = 0
        boundary.button = 0
        if let old = previous.first {
            try sendPointer("pointerout", to: old, mouse: boundary, related: path.first)
            for node in previous.prefix(while: { $0 !== common }) {
                try sendPointer("pointerleave", to: node, mouse: boundary, related: path.first)
            }
        }
        if let new = path.first {
            try sendPointer("pointerover", to: new, mouse: boundary, related: previous.first)
            for node in path.prefix(while: { $0 !== common }).reversed() {
                try sendPointer("pointerenter", to: node, mouse: boundary, related: previous.first)
            }
        }
        if let old = previous.first {
            try send("mouseout", to: old, mouse: boundary, related: path.first)
            for node in previous.prefix(while: { $0 !== common }) {
                try send("mouseleave", to: node, mouse: boundary, related: path.first, bubbles: false)
            }
        }
        if let new = path.first {
            try send("mouseover", to: new, mouse: boundary, related: previous.first)
            for node in path.prefix(while: { $0 !== common }).reversed() {
                try send("mouseenter", to: node, mouse: boundary, related: previous.first, bubbles: false)
            }
        }
    }

    @discardableResult
    private func send(
        _ type: String,
        to target: Node,
        mouse: MouseEventDetails,
        related: Node? = nil,
        bubbles: Bool = true,
        pointer: PointerEventDetails? = nil
    ) throws -> Bool {
        let event = DOMEvent(type: type, bubbles: bubbles, cancelable: bubbles)
        event.composed = type != "mouseenter" && type != "mouseleave"
        event.mouse = mouse
        event.pointer = pointer
        event.relatedTarget = related
        if let time = mouse.time { event.created = time }
        return try target.dispatchEvent(event)
    }

    private func draggableSource(in path: [Node]) -> Node? {
        for node in path {
            guard node.isElement, node.namespace == .html else { continue }
            switch node["draggable"]?.asciiLowercased {
            case "true": return node
            case "false": continue
            default:
                if (node.tag == "a" && node["href"] != nil) || (node.tag == "img" && node["src"] != nil) {
                    if let first = path.first, first.isTextEntryControl || first.isRangeInput {
                        return nil
                    }
                    return node
                }
            }
        }
        return nil
    }

    private func startDrag(from source: Node, mouse: MouseEventDetails) throws -> DragSession? {
        let store = DataTransfer()
        if source.tag == "a", let href = source["href"], !href.isEmpty {
            store.setData(href, for: "text/uri-list")
        } else if source.tag == "img", let src = source["src"], !src.isEmpty {
            store.setData(src, for: "text/uri-list")
        }
        let allowed = try sendDrag(
            "dragstart",
            to: source,
            mouse: mouse,
            dataTransfer: store,
            cancelable: true
        )
        guard allowed else {
            store.disconnect()
            return nil
        }
        store.setMode(.protected)
        return DragSession(source: source, dataTransfer: store, external: false)
    }

    private func updateDragTarget(_ session: DragSession, to target: Node?, mouse: MouseEventDetails) throws {
        if target !== session.currentTarget {
            let previous = session.currentTarget
            if let target {
                _ = try sendDrag(
                    "dragenter",
                    to: target,
                    mouse: mouse,
                    related: previous,
                    dataTransfer: session.dataTransfer,
                    cancelable: true
                )
            }
            if let previous {
                _ = try sendDrag(
                    "dragleave",
                    to: previous,
                    mouse: mouse,
                    related: target,
                    dataTransfer: session.dataTransfer,
                    cancelable: false
                )
            }
            session.currentTarget = target
            session.dropAllowed = false
        }
        if let current = session.currentTarget {
            let allowed = try sendDrag(
                "dragover",
                to: current,
                mouse: mouse,
                dataTransfer: session.dataTransfer,
                cancelable: true
            )
            session.dropAllowed = !allowed
        }
    }

    private func resolveDropEffect(for store: DataTransfer) -> String {
        if store.dropEffect != "none" { return store.dropEffect }
        switch store.effectAllowed {
        case "link", "linkMove": return "link"
        case "move": return "move"
        case "none": return "none"
        default: return "copy"
        }
    }

    private func finishDrag(mouse: MouseEventDetails, allowDrop: Bool) throws {
        guard let session = drag else { return }
        drag = nil
        let store = session.dataTransfer
        defer { store.disconnect() }
        if allowDrop, session.dropAllowed, let target = session.currentTarget {
            store.dropEffect = resolveDropEffect(for: store)
            store.setMode(.readOnly)
            let allowed = try sendDrag(
                "drop",
                to: target,
                mouse: mouse,
                dataTransfer: store,
                cancelable: true
            )
            if allowed { store.dropEffect = "none" }
        } else {
            store.dropEffect = "none"
            if let target = session.currentTarget {
                _ = try sendDrag(
                    "dragleave",
                    to: target,
                    mouse: mouse,
                    dataTransfer: store,
                    cancelable: false
                )
            }
        }
        if !session.external, let source = session.source {
            store.setMode(.protected)
            _ = try sendDrag(
                "dragend",
                to: source,
                mouse: mouse,
                dataTransfer: store,
                cancelable: false
            )
        }
    }

    @discardableResult
    private func sendDrag(
        _ type: String,
        to target: Node,
        mouse: MouseEventDetails,
        related: Node? = nil,
        dataTransfer: DataTransfer,
        cancelable: Bool
    ) throws -> Bool {
        let event = DOMEvent(type: type, bubbles: true, cancelable: cancelable)
        event.composed = true
        event.mouse = mouse
        event.relatedTarget = related
        event.dragData = dataTransfer
        if let time = mouse.time { event.created = time }
        return try target.dispatchEvent(event)
    }

    /// Pointer Events §4.2. A click is a PointerEvent that names the pointer it came from.
    /// So is the contextmenu event.
    @discardableResult
    private func sendClick(
        _ type: String,
        to target: Node,
        mouse: MouseEventDetails,
        byPointer: Bool
    ) throws -> Bool {
        let pointer = byPointer ? pointerCapture.details(buttons: mouse.buttons) : .withoutPointer
        return try send(type, to: target, mouse: mouse, pointer: pointer)
    }

    /// Pointer Events §4.2. Boundary events neither bubble nor cancel, and
    /// capture notifications stay inside their shadow tree.
    @discardableResult
    private func sendPointer(
        _ type: String,
        to target: Node,
        mouse: MouseEventDetails,
        related: Node? = nil
    ) throws -> Bool {
        let boundary = type == "pointerenter" || type == "pointerleave"
        let capture = type == "gotpointercapture" || type == "lostpointercapture"
        let event = DOMEvent(
            type: type,
            bubbles: !boundary,
            cancelable: !boundary && !capture && type != "pointercancel"
        )
        event.composed = !boundary && !capture
        var details = mouse
        details.detail = 0
        // §4.1.3. Only a press or release changes a button.
        if type != "pointerdown" && type != "pointerup" { details.button = -1 }
        event.mouse = details
        event.pointer = pointerCapture.details(buttons: mouse.buttons)
        event.relatedTarget = related
        if let time = mouse.time { event.created = time }
        return try target.dispatchEvent(event)
    }
}

extension DocumentInput.Action {
    var triggersActivation: Bool {
        switch self {
        // The native host handles reserved shortcuts before handing keys to the document.
        case .key(let key, down: true): key.key != "Escape"
        // DocumentInput currently delivers mouse pointers only.
        case .pointer(.down, _, _, _): true
        case .fullscreenVideo: true
        case .media(let command, _): command.isUserChoice
        default: false
        }
    }
}
