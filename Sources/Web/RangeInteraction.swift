import CoreGraphics
import DOM
import Layout

/// A key press commits immediately. A pointer gesture can cross several
/// steps while captured, and commits only its net change on release.
final class RangeInteraction {
    weak var geometry: ClientGeometry?

    private struct Drag {
        let field: Node
        let track: RangeGeometry
        let offset: Double
        let grabCoordinate: Double?
        let initial: Double
        var edited = false
    }

    private var drag: Drag?
    var captured: Node? { drag?.field }

    private func track(for field: Node) -> RangeGeometry? {
        guard let geometry, let viewport = geometry.viewport else { return nil }
        return geometry.box(for: field)?.rangeGeometry(scale: viewport.scale)
    }

    func begin(at point: CGPoint, in field: Node) throws {
        guard field.isRangeInput, !field.excludedFromInteraction, let track = track(for: field) else {
            return
        }
        let range = field.rangeValue
        let offset = track.grabOffset(at: point, fraction: range.fraction)
        let coord = track.coordinate(of: point)
        drag = Drag(
            field: field,
            track: track,
            offset: offset ?? 0,
            grabCoordinate: offset == nil ? nil : coord,
            initial: range.value
        )
        if offset == nil { try move(to: point) }
    }

    func move(to point: CGPoint) throws {
        guard let drag else { return }
        let field = drag.field
        guard field.isRangeInput, !field.excludedFromInteraction else {
            cancel()
            return
        }
        let range = field.rangeValue
        guard range.maximum > range.minimum,
            let fraction = drag.track.fraction(at: point, offset: drag.offset)
        else { return }
        let coord = drag.track.coordinate(of: point)
        // A trip through pixel coordinates can perturb an unconstrained decimal value.
        let value = coord == drag.grabCoordinate ? drag.initial : range.value(at: fraction)
        guard field.editRange(value) else { return }
        self.drag?.edited = true
        try field.dispatchInput()
    }

    func commit() throws {
        defer { cancel() }
        guard let drag, drag.edited, drag.field.isRangeInput, !drag.field.excludedFromInteraction,
            drag.field.rangeValue.value != drag.initial
        else { return }
        drag.field.userActionState.insert(.interacted)
        try drag.field.dispatchEvent(DOMEvent(type: "change", bubbles: true))
    }

    func cancel() {
        drag = nil
    }

    func handle(_ key: KeyboardEventDetails, in field: Node) throws -> Bool {
        guard field.isRangeInput, !field.excludedFromInteraction, !key.modifiers.ctrlKey,
            !key.modifiers.metaKey, !key.modifiers.altKey
        else { return false }
        let range = field.rangeValue
        let orientation = track(for: field)?.orientation ?? .leftToRight
        let proposed: Double
        switch key.key {
        case "Home":
            proposed = range.minimum
        case "End":
            proposed = range.maximum
        case "ArrowUp":
            proposed = range.advanced(by: orientation == .topToBottom ? -1 : 1)
        case "ArrowDown":
            proposed = range.advanced(by: orientation == .topToBottom ? 1 : -1)
        case "ArrowLeft":
            proposed = range.advanced(by: orientation == .rightToLeft ? 1 : -1)
        case "ArrowRight":
            proposed = range.advanced(by: orientation == .rightToLeft ? -1 : 1)
        default:
            return false
        }
        if range.maximum > range.minimum, field.editRange(proposed) {
            try field.dispatchUserInputAndChange()
        }
        return true
    }
}
