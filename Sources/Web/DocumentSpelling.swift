import DOM
import Foundation
import Layout

extension Node {
    /// The nearest valid HTML spellcheck attribute wins.
    var spellingEnabled: Bool {
        for ancestor in sequence(first: self, next: \.parent) {
            switch ancestor["spellcheck"]?.asciiLowercased {
            case "", "true": return true
            case "false": return false
            default: continue
            }
        }
        return true
    }
}

/// Owned by the document editor. Only text and UTF-16 offsets cross the
/// platform boundary. The checker never sees a DOM node or mutates a range.
final class DocumentSpelling {
    private final class Request: Sendable {
        let text: String
        init(_ text: String) { self.text = text }
    }

    private let results = DocumentInbox<(Request, [Range<Int>])>()
    private weak var host: Node?
    private var current: Request?
    private var errors: [Range<Int>] = []
    private(set) var checking = false
    var check: Page.SpellingChecker?

    func reset() {
        checking = false
        current = nil
        host = nil
        errors = []
        results.removeAll { _ in true }
    }

    func committedEdit(in host: Node) {
        reset()
        guard let check, host.isConnected, host.userActionState.contains(.focus),
            host.isEditable, host.spellingEnabled
        else { return }
        let text = TextEditing.HostTextMap(host: host, forSpelling: true).text
        guard !text.isEmpty else { return }
        self.host = host
        let request = Request(text)
        checking = true
        current = request
        check(text) { [weak results, weak request] ranges in
            guard let request else { return }
            results?.post((request, ranges), at: .now)
        }
    }

    func observe(_ wake: @escaping @Sendable () -> Void) { results.observe(wake) }
    var nextDeadline: ContinuousClock.Instant? { checking ? results.nextDeadline : nil }

    private func currentMap() -> TextEditing.HostTextMap? {
        guard let current, let host, host.isConnected, host.userActionState.contains(.focus),
            host.isEditable, host.spellingEnabled, host.markedTextRange == nil
        else { return nil }
        let map = TextEditing.HostTextMap(host: host, forSpelling: true)
        return map.text.utf16.elementsEqual(current.text.utf16) ? map : nil
    }

    func deliver() -> Bool {
        guard let (request, ranges) = results.take(before: nil)?.message,
            request === current
        else { return false }
        checking = false
        guard currentMap() != nil else { return false }
        let length = request.text.utf16.count
        errors = ranges.filter {
            !$0.isEmpty && $0.lowerBound >= 0 && $0.upperBound <= length
        }
        return !errors.isEmpty
    }

    func highlight(in layout: LayoutEngine) -> HighlightLayer? {
        guard !errors.isEmpty, let map = currentMap() else { return nil }
        let ranges = errors.compactMap { range in
            let start = map.boundaryPoint(at: range.lowerBound, preferEnd: false)
            let end = map.boundaryPoint(at: range.upperBound, preferEnd: true)
            return layout.textSelection(
                startContainer: start.node,
                startOffset: start.offset,
                endContainer: end.node,
                endOffset: end.offset
            )
        }
        return ranges.isEmpty ? nil : HighlightLayer(spellingErrors: ranges)
    }
}
