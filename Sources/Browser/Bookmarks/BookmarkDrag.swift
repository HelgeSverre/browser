import AppKit
import Interface
import Profile
import Workspace

/// Following a press on a bookmark until its release, as the bar and the panel both do.
@MainActor
enum BookmarkDrag {
    private static let escapeKey: UInt16 = 53

    /// What a followed press reads from a window: its drags, its release and the keys, of which
    /// Escape gives a drag up.
    static let events: NSEvent.EventTypeMask = [.leftMouseUp, .leftMouseDragged, .keyDown]

    /// Follows a press. Once the pointer has travelled past the tab strip's threshold the press is
    /// a drag: `begin` is called once, `move` with each drag event from then on, and `end` with
    /// whether the piece is dropped. Escape ends the drag without a drop.
    ///
    /// The events are read here because a release outside the view may never reach `mouseUp`.
    ///
    /// - Parameter begin: Returns false when there is nothing to drag any more.
    /// - Returns: The release, when the press never became a drag, and nil otherwise.
    static func follow(
        _ press: NSEvent,
        next: () -> NSEvent?,
        begin: () -> Bool,
        move: (NSEvent) -> Void,
        end: (_ drops: Bool) -> Void
    ) -> NSEvent? {
        let start = press.locationInWindow
        var isDragging = false
        var isOver = false
        while let event = next() {
            switch event.type {
            case .leftMouseUp:
                if isDragging { end(true) }
                return isDragging || isOver ? nil : event
            case .leftMouseDragged where !isOver:
                if !isDragging {
                    let point = event.locationInWindow
                    guard hypot(point.x - start.x, point.y - start.y) > TabStripView.dragThreshold else {
                        continue
                    }
                    guard begin() else {
                        isOver = true
                        continue
                    }
                    isDragging = true
                }
                move(event)
            case .keyDown where event.keyCode == escapeKey && isDragging:
                end(false)
                isDragging = false
                isOver = true
            default: continue
            }
        }
        // The events ran out before a release: nothing is dropped.
        if isDragging { end(false) }
        return nil
    }
}
